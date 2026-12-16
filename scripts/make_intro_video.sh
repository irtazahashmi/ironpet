#!/bin/bash
# Generates the narrated website hero intro video (intro.mp4), poster (intro.jpg),
# and WebVTT captions (intro.vtt) in web/public/videos/ using neural AI voiceover (edge-tts)
# and macOS AVFoundation (tools/compose_intro_video.swift).
#
# Optional env vars:
#   VOICE=en-US-AndrewMultilingualNeural  (any edge-tts neural voice)
#   RATE=                                 (optional speaking rate adjustment, e.g. +2%)
set -euo pipefail
cd "$(dirname "$0")/.."

REPO_ROOT="$(pwd)"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/web/public/videos}"
VOICE="${VOICE:-en-US-AndrewMultilingualNeural}"
RATE="${RATE:-}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ironpet-intro.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Generating AI voiceover segments with $VOICE${RATE:+ (rate $RATE)}..."

python3 - "$REPO_ROOT" "$TMP_DIR" "$VOICE" "$RATE" <<'PY'
import json, os, subprocess, sys, time

repo_root, tmp_dir, voice, rate = sys.argv[1:5]
vid = os.path.join(repo_root, "web", "public", "videos")

scenes_spec = [
    {
        "id": "01-intro",
        "badge": "Always beside you",
        "spoken": "Meet ironpet. Your free, open-source personal AI superhero that lives right on your Mac.",
        "caption": "Meet ironpet. Your free, open-source personal AI superhero that lives right on your Mac.",
        "clips": [os.path.join(vid, "pet.mp4")],
        "leadIn": 0.35,
        "tailOut": 0.45,
    },
    {
        "id": "02-memory",
        "badge": "Memory & call prep",
        "spoken": "As you chat and finish meetings, it remembers the people, projects, and promises that matter. Every page stays plain, editable, and local on your device.",
        "caption": "As you chat and finish meetings, it remembers the people, projects, and promises that matter. Every page stays plain, editable, and local on your device.",
        "clips": [os.path.join(vid, "memory.mp4")],
        "leadIn": 0.30,
        "tailOut": 0.45,
    },
    {
        "id": "03-inbox",
        "badge": "Meetings & Inbox",
        "spoken": "Record calls locally with speaker recognition. Follow-ups from meetings and emails waiting on a reply land together in one clean Inbox.",
        "caption": "Record calls locally with speaker recognition. Follow-ups from meetings and emails waiting on a reply land together in one clean Inbox.",
        "clips": [os.path.join(vid, "inbox.mp4")],
        "leadIn": 0.30,
        "tailOut": 0.45,
    },
    {
        "id": "04-chat",
        "badge": "Chat & approvals",
        "spoken": "Click your pet anytime to chat, speak with your voice, or ask about your screen. Before it edits a file or runs a command, it always asks for your approval first.",
        "caption": "Click your pet anytime to chat, speak with your voice, or ask about your screen. Before it edits a file or runs a command, it always asks for your approval first.",
        "clips": [os.path.join(vid, "chat.mp4")],
        "leadIn": 0.30,
        "tailOut": 0.45,
    },
    {
        "id": "05-agents-dashboards",
        "badge": "Agents & dashboards",
        "spoken": "It watches coding agents like Claude Code, Cursor, and Codex in the background, and builds custom live dashboards whenever you ask in plain English.",
        "caption": "It watches coding agents like Claude Code, Cursor, and Codex in the background, and builds custom live dashboards whenever you ask in plain English.",
        "clips": [os.path.join(vid, "agents.mp4"), os.path.join(vid, "dashboards.mp4")],
        "leadIn": 0.30,
        "tailOut": 0.45,
    },
    {
        "id": "06-outro",
        "badge": "Catch-up & multi-pet",
        "spoken": "Step away from your desk and come back to one quiet catch-up bubble. Run parallel pets for parallel work, or reach them from your iPhone. Free and open source at ironpet dot A I.",
        "caption": "Step away from your desk and come back to one quiet catch-up bubble. Run parallel pets for parallel work, or reach them from your iPhone. Free and open source at ironpet.ai.",
        "clips": [os.path.join(vid, "welcome.mp4"), os.path.join(vid, "multi.mp4")],
        "leadIn": 0.30,
        "tailOut": 1.8,
        "isOutro": True,
    },
]

manifest_scenes = []
for sc in scenes_spec:
    mp3_path = os.path.join(tmp_dir, f"{sc['id']}.mp3")
    audio_path = os.path.join(tmp_dir, f"{sc['id']}.m4a")
    cmd = [
        "uvx", "--from", "edge-tts", "edge-tts",
        "--voice", voice,
        "--text", sc["spoken"],
        "--write-media", mp3_path,
    ]
    if rate and rate not in ("+0%", "0%", "-0%"):
        cmd.extend(["--rate", rate])
    for attempt in range(4):
        try:
            subprocess.run(cmd, check=True, timeout=30)
            break
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 3:
                raise
            time.sleep(1.5 * (attempt + 1))
    subprocess.run(
        ["afconvert", "-f", "m4af", "-d", "aac@48000", "-c", "1", "-b", "160000", mp3_path, audio_path],
        check=True,
    )
    print(f"  synthesized {sc['id']}")
    time.sleep(0.3)
    manifest_scenes.append({
        "id": sc["id"],
        "badge": sc["badge"],
        "caption": sc["caption"],
        "audioPath": audio_path,
        "clips": sc["clips"],
        "leadIn": sc["leadIn"],
        "tailOut": sc["tailOut"],
        "isOutro": sc.get("isOutro", False),
    })

manifest = {
    "width": 1920,
    "height": 1080,
    "fps": 30,
    "repoRoot": repo_root,
    "scenes": manifest_scenes,
}
with open(os.path.join(tmp_dir, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
PY

echo "Compiling compositor..."
swiftc -O "$REPO_ROOT/tools/compose_intro_video.swift" -o "$TMP_DIR/compose_intro_video"

"$TMP_DIR/compose_intro_video" \
  "$TMP_DIR/manifest.json" \
  "$OUT_DIR/intro.mp4" \
  "$OUT_DIR/intro.jpg" \
  "$OUT_DIR/intro.vtt" \
  "$OUT_DIR/stage-backdrop.jpg"

ls -lh "$OUT_DIR/intro.mp4" "$OUT_DIR/intro.jpg" "$OUT_DIR/intro.vtt" "$OUT_DIR/stage-backdrop.jpg"
