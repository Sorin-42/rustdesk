//! Per-ticket feature switches (owner policy), enforced on the Mac.

use serde::{Deserialize, Serialize};

/// Clipboard direction. `In` = operator → Mac, `Out` = Mac → operator.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum ClipDir {
    #[default]
    Off,
    In,
    Out,
    Both,
}

/// File direction. `Up` = operator → Mac, `Down` = Mac → operator.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum FileDir {
    #[default]
    Off,
    Up,
    Down,
    Both,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct Caps {
    #[serde(default)]
    pub clip: ClipDir,
    #[serde(default)]
    pub files: FileDir,
    #[serde(default)]
    pub max_mb: u64,
}

impl Caps {
    pub fn clip_into_mac(&self) -> bool {
        matches!(self.clip, ClipDir::In | ClipDir::Both)
    }
    pub fn clip_out_of_mac(&self) -> bool {
        matches!(self.clip, ClipDir::Out | ClipDir::Both)
    }
    pub fn any_clip(&self) -> bool {
        self.clip != ClipDir::Off
    }
    pub fn files_up(&self) -> bool {
        matches!(self.files, FileDir::Up | FileDir::Both)
    }
    pub fn files_down(&self) -> bool {
        matches!(self.files, FileDir::Down | FileDir::Both)
    }
    pub fn any_files(&self) -> bool {
        self.files != FileDir::Off
    }
    /// `true` when a transfer of `bytes` is within `max_mb` (0 = no transfers allowed).
    pub fn size_ok(&self, bytes: u64) -> bool {
        self.max_mb > 0 && bytes <= self.max_mb.saturating_mul(1024 * 1024)
    }
}
