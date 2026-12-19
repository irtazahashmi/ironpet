#!/usr/bin/env python3
"""Converts the voice gate to Core ML. The result is committed as Resources/voice-gate/VoiceGate.mlpackage, so this runs
only when the model changes. Nothing in the build calls it.

The voice gate is a 4-layer multilingual MiniLM encoder with a 3-way head (command, question, noise), fine-tuned from
sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2 (Apache 2.0). The weights come from the trained model's fp32 ONNX
export. This script rebuilds the encoder in plain PyTorch from the ONNX initializers, converts it to an ML program with
fixed inputs input_ids and attention_mask (Int32, 1x64), fp16 compute and int8 weights, and prints how it agrees with the
int8 ONNX model the 0.89 threshold was tuned on.

Needs: torch, onnx, onnxruntime, numpy, tokenizers and coremltools (the venv at ~/gate-work/venv has all but coremltools:
`uv pip install --python <python> --target <dir> coremltools`, then `PYTHONPATH=<dir>`).

Run:
  python scripts/voice_gate_coreml.py MODEL_DIR OUT_DIR [--bench bench.json] [--dev dev.jsonl]
MODEL_DIR holds model.onnx (fp32), model.int8.onnx, tokenizer.json and config.json. OUT_DIR receives VoiceGate.mlpackage,
tokenizer.json and config.json. --bench and --dev are optional and enable the parity and threshold report.
"""
import argparse, json, os, shutil
import numpy as np
import onnx, torch, torch.nn as nn
from onnx import numpy_helper

LABELS = ["command", "question", "noise"]
THRESHOLD = 0.89
MAXLEN = 64


def load_weights(path):
    model = onnx.load(path)
    init = {i.name: numpy_helper.to_array(i) for i in model.graph.initializer}
    state = {k[2:]: torch.tensor(v) for k, v in init.items() if k.startswith("m.")}
    # The exporter folded the attention and feed-forward weights into MatMul constants, stored transposed.
    for node in model.graph.node:
        if node.op_type == "MatMul" and node.input[1] in init and not node.input[1].startswith("m."):
            scope = node.name.strip("/").split("/")
            state[".".join(scope[1:-1]) + ".weight"] = torch.tensor(init[node.input[1]].T.copy())
    return state


class Encoder(nn.Module):
    """BERT encoder, mean pooling and the head, with no masking code the converter cannot read."""

    def __init__(self, sd):
        super().__init__()
        self.sd = {k: nn.Parameter(v, requires_grad=False) for k, v in sd.items()}
        for i, v in enumerate(self.sd.values()):
            self.register_parameter("p%d" % i, v)

    def lin(self, x, p):
        return x @ self.sd[p + ".weight"].T + self.sd[p + ".bias"]

    def ln(self, x, p):
        # BERT's epsilon is 1e-12.
        return nn.functional.layer_norm(x, (384,), self.sd[p + ".weight"], self.sd[p + ".bias"], 1e-12)

    def forward(self, ids, mask):
        t = ids.shape[1]
        e = "enc.embeddings."
        # Position ids start at 0, not 2 as in RoBERTa.
        x = self.sd[e + "word_embeddings.weight"][ids.long()] + self.sd[e + "position_embeddings.weight"][torch.arange(t)] \
            + self.sd[e + "token_type_embeddings.weight"][0]
        x = self.ln(x, e + "LayerNorm")
        mf = mask.float()
        bias = (1.0 - mf)[:, None, None, :] * -1e4
        for layer in range(4):
            p = "enc.encoder.layer.%d." % layer

            def heads(v):
                return v.reshape(1, t, 12, 32).permute(0, 2, 1, 3)

            q, k, v = [heads(self.lin(x, p + "attention.self." + n)) for n in ("query", "key", "value")]
            a = ((q @ k.transpose(-1, -2)) / 32 ** 0.5 + bias).softmax(-1) @ v
            a = a.permute(0, 2, 1, 3).reshape(1, t, 384)
            x = self.ln(x + self.lin(a, p + "attention.output.dense"), p + "attention.output.LayerNorm")
            h = nn.functional.gelu(self.lin(x, p + "intermediate.dense"))
            x = self.ln(x + self.lin(h, p + "output.dense"), p + "output.LayerNorm")
        m = mf.unsqueeze(-1)
        pooled = (x * m).sum(1) / m.sum(1).clamp(min=1)
        return (pooled @ self.sd["head.weight"].T + self.sd["head.bias"]).softmax(-1)


def pick_threshold(p, y, target=0.01):
    """Smallest max-probability threshold with fewer than `target` of all commands decided as noise."""
    conf, pred, ncmd = p.max(1), p.argmax(1), (y == 0).sum()
    for t in [0.0] + sorted(set(np.round(conf, 4).tolist())):
        if ((y == 0) & (conf >= t) & (pred == 2)).sum() / ncmd < target:
            return float(t)
    return 1.01


def encode(tok, text):
    ids = tok.encode(text).ids[:MAXLEN]
    n = len(ids)
    return (np.array([ids + [1] * (MAXLEN - n)], np.int32), np.array([[1] * n + [0] * (MAXLEN - n)], np.int32))


def predict(ml, tok, texts):
    return np.array([ml.predict(dict(zip(("input_ids", "attention_mask"), encode(tok, t))))["probs"][0] for t in texts])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model_dir")
    ap.add_argument("out_dir")
    ap.add_argument("--bench")
    ap.add_argument("--dev")
    args = ap.parse_args()
    import coremltools as ct
    from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights
    from tokenizers import Tokenizer

    net = Encoder(load_weights(os.path.join(args.model_dir, "model.onnx"))).eval()
    example = (torch.ones(1, MAXLEN, dtype=torch.int32), torch.ones(1, MAXLEN, dtype=torch.int32))
    exported = torch.export.export(net, example).run_decompositions({})
    ml = ct.convert(
        exported,
        inputs=[ct.TensorType(name="input_ids", shape=(1, MAXLEN), dtype=np.int32),
                ct.TensorType(name="attention_mask", shape=(1, MAXLEN), dtype=np.int32)],
        outputs=[ct.TensorType(name="probs")], compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS14)
    ml = linear_quantize_weights(ml, OptimizationConfig(global_config=OpLinearQuantizerConfig(
        mode="linear_symmetric", weight_threshold=512)))
    os.makedirs(args.out_dir, exist_ok=True)
    package = os.path.join(args.out_dir, "VoiceGate.mlpackage")
    shutil.rmtree(package, ignore_errors=True)
    ml.save(package)
    for name in ("tokenizer.json", "config.json"):
        shutil.copy(os.path.join(args.model_dir, name), os.path.join(args.out_dir, name))
    print("saved", package)

    if not (args.bench or args.dev):
        return
    import onnxruntime as ort
    tok = Tokenizer.from_file(os.path.join(args.model_dir, "tokenizer.json"))
    tok.no_padding()
    session = ort.InferenceSession(os.path.join(args.model_dir, "model.int8.onnx"), providers=["CPUExecutionProvider"])

    def onnx_probs(texts):
        out = []
        for t in texts:
            ids = np.array([tok.encode(t).ids], np.int64)
            out.append(session.run(None, {"input_ids": ids, "attention_mask": np.ones_like(ids)})[0][0])
        return np.array(out)

    if args.bench:
        rows = [r for r in json.load(open(args.bench)) if not r["ambiguous"]]
        texts = [r["clean"] for r in rows]
        y = np.array([LABELS.index(r["label"]) for r in rows])
        pc, po = predict(ml, tok, texts), onnx_probs(texts)
        stop = lambda p: (p.max(1) >= THRESHOLD) & (p.argmax(1) < 2)
        print("bench n=%d  core ml correct=%d  int8 onnx correct=%d  labels agree=%d  stop decision agrees=%d"
              % (len(y), (pc.argmax(1) == y).sum(), (po.argmax(1) == y).sum(), (pc.argmax(1) == po.argmax(1)).sum(),
                 (stop(pc) == stop(po)).sum()))
    if args.dev:
        rows = [json.loads(line) for line in open(args.dev)]
        y = np.array([LABELS.index(r["label"]) for r in rows])
        texts = [r["text"] for r in rows]
        print("dev threshold  core ml=%.4f  int8 onnx=%.4f  (shipped: %.2f)"
              % (pick_threshold(predict(ml, tok, texts), y), pick_threshold(onnx_probs(texts), y), THRESHOLD))


if __name__ == "__main__":
    main()
