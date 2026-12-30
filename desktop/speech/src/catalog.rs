//! The models the helper can download: one table with every file, URL, size and SHA-256. Each URL names a fixed revision of the
//! repository, so a file changed upstream fails the hash check instead of being used. Files live under
//! `<data folder>/speech-models/<model id>/`.

use std::path::{Path, PathBuf};

use ironpet_shell_core::model_download::Pinned;

pub struct File {
    /// The file name under the model's folder.
    pub name: &'static str,
    pub url: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

impl File {
    pub fn pinned(&self) -> Pinned<'static> {
        Pinned { url: self.url, bytes: self.bytes, sha256: self.sha256 }
    }
}

pub struct Model {
    /// What the host calls it: `whisper-small`, `whisper-turbo`, `supertonic-3`, `speakers`.
    pub id: &'static str,
    pub files: &'static [File],
}

impl Model {
    pub fn bytes(&self) -> u64 {
        self.files.iter().map(|f| f.bytes).sum()
    }

    pub fn folder(&self, root: &Path) -> PathBuf {
        root.join("speech-models").join(self.id)
    }

    pub fn path(&self, root: &Path, name: &str) -> PathBuf {
        self.folder(root).join(name)
    }

    /// Every file is there with its pinned size. The hash was checked before the file was renamed into place.
    pub fn is_ready(&self, root: &Path) -> bool {
        self.files.iter().all(|f| std::fs::metadata(self.path(root, f.name)).is_ok_and(|m| m.len() == f.bytes))
    }

    /// Bytes of the files that are in place plus the partial files, for a row that shows progress after a restart.
    pub fn bytes_on_disk(&self, root: &Path) -> u64 {
        self.files
            .iter()
            .map(|f| {
                let path = self.path(root, f.name);
                let done = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                if done == f.bytes {
                    done
                } else {
                    std::fs::metadata(ironpet_shell_core::model_download::part_path(&path)).map(|m| m.len()).unwrap_or(0)
                }
            })
            .sum()
    }
}

const WHISPER: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1";
const SUPERTONIC: &str = "https://huggingface.co/Supertone/supertonic-3/resolve/3cadd1ee6394adea1bd021217a0e650ede09a323";
const WESPEAKER: &str = "https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM/resolve/f0c48c298fd835726c27956a5d617bad7115627e";

pub const WHISPER_SMALL: Model = Model {
    id: "whisper-small",
    files: &[File {
        name: "ggml-small.bin",
        url: const_format::concatcp!(WHISPER, "/ggml-small.bin"),
        bytes: 487_601_967,
        sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
    }],
};

/// Whisper Large v3 Turbo, quantized to 5 bits so it runs on a CPU. The Mac and the iPhone call the same model "Large v3 Turbo".
pub const WHISPER_TURBO: Model = Model {
    id: "whisper-turbo",
    files: &[File {
        name: "ggml-large-v3-turbo-q5_0.bin",
        url: const_format::concatcp!(WHISPER, "/ggml-large-v3-turbo-q5_0.bin"),
        bytes: 574_041_195,
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
    }],
};

/// The WeSpeaker ResNet34 speaker embedding model (VoxCeleb, large-margin fine-tuned), CC-BY-4.0.
pub const SPEAKERS: Model = Model {
    id: "speakers",
    files: &[File {
        name: "voxceleb_resnet34_LM.onnx",
        url: const_format::concatcp!(WESPEAKER, "/voxceleb_resnet34_LM.onnx"),
        bytes: 26_530_309,
        sha256: "7bb2f06e9df17cdf1ef14ee8a15ab08ed28e8d0ef5054ee135741560df2ec068",
    }],
};

macro_rules! supertonic_file {
    ($path:literal, $name:literal, $bytes:expr, $sha:literal) => {
        File { name: $name, url: const_format::concatcp!(SUPERTONIC, "/", $path), bytes: $bytes, sha256: $sha }
    };
}

/// Supertonic-3 from Supertone: four ONNX stages, two small JSON files and the ten voice styles. BigScience OpenRAIL-M.
pub const SUPERTONIC_3: Model = Model {
    id: "supertonic-3",
    files: &[
        supertonic_file!("onnx/text_encoder.onnx", "text_encoder.onnx", 36_416_150, "c7befd5ea8c3119769e8a6c1486c4edc6a3bc8365c67621c881bbb774b9902ff"),
        supertonic_file!("onnx/duration_predictor.onnx", "duration_predictor.onnx", 3_700_147, "c3eb91414d5ff8a7a239b7fe9e34e7e2bf8a8140d8375ffb14718b1c639325db"),
        supertonic_file!("onnx/vector_estimator.onnx", "vector_estimator.onnx", 256_534_781, "883ac868ea0275ef0e991524dc64f16b3c0376efd7c320af6b53f5b780d7c61c"),
        supertonic_file!("onnx/vocoder.onnx", "vocoder.onnx", 101_424_195, "085de76dd8e8d5836d6ca66826601f615939218f90e519f70ee8a36ed2a4c4ba"),
        supertonic_file!("onnx/tts.json", "tts.json", 8_253, "42078d3aef1cd43ab43021f3c54f47d2d75ceb4e75f627f118890128b06a0d09"),
        supertonic_file!("onnx/unicode_indexer.json", "unicode_indexer.json", 277_676, "9bf7346e43883a81f8645c81224f786d43c5b57f3641f6e7671a7d6c493cb24f"),
        supertonic_file!("voice_styles/F1.json", "F1.json", 292_046, "bbdec6ee00231c2c742ad05483df5334cab3b52fda3ba38e6a07059c4563dbc2"),
        supertonic_file!("voice_styles/F2.json", "F2.json", 292_423, "7c722c6a72707b1a77f035d67f0d1351ba187738e06f7683e8c72b1df3477fc6"),
        supertonic_file!("voice_styles/F3.json", "F3.json", 290_794, "12f6ef2573baa2defa1128069cb59f203e3ab67c92af77b42df8a0e3a2f7c6ab"),
        supertonic_file!("voice_styles/F4.json", "F4.json", 291_808, "c2fa764c1225a76dfc3e2c73e8aa4f70d9ee48793860eb34c295fff01c2e032b"),
        supertonic_file!("voice_styles/F5.json", "F5.json", 291_479, "45966e73316415626cf41a7d1c6f3b4c70dbc1ba2bee5c1978ef0ce33244fc8d"),
        supertonic_file!("voice_styles/M1.json", "M1.json", 291_748, "e35604687f5d23694b8e91593a93eec0e4eca6c0b02bb8ed69139ab2ea6b0a5b"),
        supertonic_file!("voice_styles/M2.json", "M2.json", 292_055, "b76cbf62bac707c710cf0ae5aba5e31eea1a6339a9734bfae33ab98499534a50"),
        supertonic_file!("voice_styles/M3.json", "M3.json", 290_198, "ea1ac35ccb91b0d7ecad533a2fbd0eec10c91513d8951e3b25fbba99954e159b"),
        supertonic_file!("voice_styles/M4.json", "M4.json", 291_522, "ca8eefad4fcd989c9379032ff3e50738adc547eeb5e221b82593a6d7b3bac303"),
        supertonic_file!("voice_styles/M5.json", "M5.json", 291_469, "dd22b92740314321f8ae11c5e87f8dd60d060f15dd3a632b5adf77f471f77af2"),
    ],
};

pub const ALL: &[&Model] = &[&WHISPER_SMALL, &WHISPER_TURBO, &SUPERTONIC_3, &SPEAKERS];

pub fn find(id: &str) -> Option<&'static Model> {
    ALL.iter().copied().find(|m| m.id == id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_file_is_pinned_to_a_revision_and_a_hash() {
        for model in ALL {
            for file in model.files {
                assert_eq!(file.sha256.len(), 64, "{}/{} has no real SHA-256", model.id, file.name);
                assert!(file.sha256.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()), "{}/{}", model.id, file.name);
                assert!(file.url.starts_with("https://huggingface.co/"), "{}", file.url);
                assert!(file.url.contains("/resolve/") && !file.url.contains("/resolve/main/"), "{} is not pinned to a revision", file.url);
                assert!(file.bytes > 0);
            }
        }
    }

    #[test]
    fn ids_are_unique_and_folders_are_under_speech_models() {
        let mut ids: Vec<_> = ALL.iter().map(|m| m.id).collect();
        ids.sort();
        ids.dedup();
        assert_eq!(ids.len(), ALL.len());
        assert!(WHISPER_SMALL.path(Path::new("/r"), "x").ends_with("speech-models/whisper-small/x"));
        assert_eq!(find("speakers").map(|m| m.id), Some("speakers"));
        assert!(find("kokoro").is_none());
    }
}
