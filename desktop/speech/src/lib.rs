//! The speech helper: whisper.cpp for transcription, Supertonic-3 for spoken replies and a speaker model for voices, all on this
//! computer. `ironpet-speech` (the binary) runs the protocol in `server`; the desktop app links `whisper` only (the `onnx` feature
//! is off there).

pub mod catalog;
pub mod wav;
pub mod whisper;

#[cfg(feature = "onnx")]
pub mod supertonic;
#[cfg(feature = "onnx")]
pub mod fbank;
#[cfg(feature = "onnx")]
pub mod speaker;
#[cfg(feature = "onnx")]
pub mod engine;
pub mod server;
