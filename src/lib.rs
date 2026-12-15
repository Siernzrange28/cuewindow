//! CueWindow portable Rust core.
//!
//! Owns visible accessibility control matching, interruptible command parsing,
//! cancellation, stale target validation, and single-press confirmation gating.
//! Compiles as a zero-dependency `staticlib` + `rlib` with a clean C ABI.

pub mod engine;
pub mod ffi;
pub mod intent;
pub mod json;
pub mod matcher;
pub mod model;

pub use engine::CueEngine;
pub use intent::{detect_partial_interrupt, parse_command, ParsedIntent, PartialInterrupt};
pub use matcher::{
    find_visible_matches, match_unique_visible, normalize_label, MatchTier, UniqueMatch,
};
pub use model::{
    ActionDecision, AuditEvent, CommandSource, ControlItem, EngineStatus, PendingAction,
    RejectReason, SnapshotDiff, VoicePolicyDecision, WindowSnapshot, WindowTarget,
    DEFAULT_CONFIRMATION_TTL_MS,
};
