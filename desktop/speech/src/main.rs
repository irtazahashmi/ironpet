//! `ironpet-speech`: the helper IronPetHost starts on Windows and Linux. It reads one JSON request per line on stdin and answers on
//! stdout (see `server`). It exits when stdin closes, which is when the host exits. Models live under
//! `<data folder>/speech-models/`; the data folder is `IRONPET_ROOT` or the platform default.

use std::io::{self, BufReader};

use ironpet_shell_core::wake_model::data_root;
use ironpet_speech::engine::RealEngine;
use ironpet_speech::server::{serve, IDLE_UNLOAD};

fn main() {
    let Some(root) = data_root() else {
        eprintln!("ironpet-speech: cannot find the data folder");
        std::process::exit(2);
    };
    serve(BufReader::new(io::stdin()), Box::new(io::stdout()), root.clone(), RealEngine::new(root), IDLE_UNLOAD);
    // ONNX Runtime's destructors can hang at exit on some systems. Everything is written and flushed at this point.
    std::process::exit(0);
}
