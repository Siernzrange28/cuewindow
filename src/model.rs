//! Core domain types for CueWindow.

/// Maximum sanitized length for visible control labels and window titles.
pub const MAX_LABEL_CHARS: usize = 120;
/// Maximum sanitized length for control and window identifiers.
pub const MAX_ID_CHARS: usize = 160;
/// Maximum sanitized length for incoming user commands or transcripts.
pub const MAX_COMMAND_CHARS: usize = 200;
/// Default confirmation window before a pending press request becomes stale.
pub const DEFAULT_CONFIRMATION_TTL_MS: u64 = 15_000;

/// Sanitize display/control text: strip control characters, collapse whitespace,
/// and bound length on a valid UTF-8 scalar boundary.
pub fn sanitize_text(raw: &str, max_chars: usize) -> String {
    let mut out = String::new();
    let mut prev_space = true;
    let mut count = 0usize;

    for ch in raw.chars() {
        if count >= max_chars {
            break;
        }
        if ch.is_control() || ch.is_whitespace() {
            if !prev_space && count < max_chars {
                out.push(' ');
                count += 1;
                prev_space = true;
            }
        } else {
            out.push(ch);
            count += 1;
            prev_space = false;
        }
    }

    while out.ends_with(' ') {
        out.pop();
    }
    out
}

/// Sanitize identifiers (window IDs, control IDs, roles) preserving non-whitespace
/// characters while removing control characters and bounding length.
pub fn sanitize_id(raw: &str, max_chars: usize) -> String {
    raw.trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(max_chars)
        .collect()
}

/// A single visible/accessible interactive control reported by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlItem {
    pub id: String,
    pub label: String,
    pub role: String,
    pub enabled: bool,
    pub visible: bool,
}

impl ControlItem {
    pub fn sanitized(
        id: impl AsRef<str>,
        label: impl AsRef<str>,
        role: impl AsRef<str>,
        enabled: bool,
        visible: bool,
    ) -> Self {
        Self {
            id: sanitize_id(id.as_ref(), MAX_ID_CHARS),
            label: sanitize_text(label.as_ref(), MAX_LABEL_CHARS),
            role: sanitize_id(role.as_ref(), 48),
            enabled,
            visible,
        }
    }
}

/// The single explicitly selected window target for an observation session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowTarget {
    pub window_id: String,
    pub window_title: String,
    pub app_name: String,
    pub app_pid: i32,
    pub is_demo: bool,
}

impl WindowTarget {
    pub fn sanitized(
        window_id: impl AsRef<str>,
        window_title: impl AsRef<str>,
        app_name: impl AsRef<str>,
        app_pid: i32,
        is_demo: bool,
    ) -> Self {
        Self {
            window_id: sanitize_id(window_id.as_ref(), MAX_ID_CHARS),
            window_title: sanitize_text(window_title.as_ref(), MAX_LABEL_CHARS),
            app_name: sanitize_text(app_name.as_ref(), 80),
            app_pid,
            is_demo,
        }
    }
}

/// A point-in-time snapshot of the selected window's accessible controls and focus state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowSnapshot {
    pub window_id: String,
    pub window_title: String,
    pub app_name: String,
    pub app_pid: i32,
    pub window_focused: bool,
    pub frontmost_window_id: String,
    pub controls: Vec<ControlItem>,
    pub captured_at_ms: u64,
}

impl WindowSnapshot {
    pub fn sanitized(mut self) -> Self {
        self.window_id = sanitize_id(&self.window_id, MAX_ID_CHARS);
        self.window_title = sanitize_text(&self.window_title, MAX_LABEL_CHARS);
        self.app_name = sanitize_text(&self.app_name, 80);
        self.frontmost_window_id = sanitize_id(&self.frontmost_window_id, MAX_ID_CHARS);
        self.controls = self
            .controls
            .into_iter()
            .map(|c| ControlItem::sanitized(c.id, c.label, c.role, c.enabled, c.visible))
            .filter(|c| !c.id.is_empty() && !c.label.is_empty())
            .collect();
        self
    }
}

/// Origin of a user command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandSource {
    Typed,
    VoiceFinal,
    VoicePartial,
}

impl CommandSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Typed => "typed",
            Self::VoiceFinal => "voice_final",
            Self::VoicePartial => "voice_partial",
        }
    }
}

/// A staged single-press request waiting for separate physical user confirmation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingAction {
    pub request_id: u64,
    pub snapshot_revision: u64,
    pub window_id: String,
    pub window_title: String,
    pub app_pid: i32,
    pub control_id: String,
    pub control_label: String,
    pub control_role: String,
    pub query_label: String,
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
}

/// Exact reason an action or confirmation was rejected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RejectReason {
    SessionStopped,
    NoSnapshot,
    NoPendingAction,
    DuplicateOrConsumed,
    RequestIdMismatch,
    Expired,
    WindowSwitched,
    FocusLost,
    ControlMissing,
    ControlDisabled,
    ControlHidden,
    ControlLabelChanged,
    ControlIdentityChanged,
    AmbiguousMatch,
    EmptyQuery,
    NoMatchingControl,
    UnrecognizedCommand,
}

impl RejectReason {
    pub fn code(self) -> &'static str {
        match self {
            Self::SessionStopped => "session_stopped",
            Self::NoSnapshot => "no_snapshot",
            Self::NoPendingAction => "no_pending_action",
            Self::DuplicateOrConsumed => "duplicate_or_consumed",
            Self::RequestIdMismatch => "request_id_mismatch",
            Self::Expired => "expired",
            Self::WindowSwitched => "window_switched",
            Self::FocusLost => "focus_lost",
            Self::ControlMissing => "control_missing",
            Self::ControlDisabled => "control_disabled",
            Self::ControlHidden => "control_hidden",
            Self::ControlLabelChanged => "control_label_changed",
            Self::ControlIdentityChanged => "control_identity_changed",
            Self::AmbiguousMatch => "ambiguous_match",
            Self::EmptyQuery => "empty_query",
            Self::NoMatchingControl => "no_matching_control",
            Self::UnrecognizedCommand => "unrecognized_command",
        }
    }
}

/// Result of ingesting a new control snapshot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotDiff {
    pub changed: bool,
    pub revision: u64,
    pub added_count: usize,
    pub removed_count: usize,
    pub updated_count: usize,
    pub visible_count: usize,
    pub pending_invalidated: bool,
    pub invalidation_reason: Option<RejectReason>,
    pub message: String,
}

/// Structured decision emitted by the Rust core for commands, partials, cancels, and confirmations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionDecision {
    Highlighted {
        query: String,
        matches: Vec<ControlItem>,
    },
    Listed {
        controls: Vec<ControlItem>,
    },
    PendingCreated {
        pending: PendingAction,
        replaced_request_id: Option<u64>,
    },
    Cancelled {
        cancelled_request_id: Option<u64>,
        reason: String,
    },
    ExecutePress {
        request_id: u64,
        window_id: String,
        control_id: String,
        control_label: String,
        control_role: String,
    },
    Rejected {
        reason: RejectReason,
        message: String,
        candidates: Vec<ControlItem>,
    },
    NoOp {
        message: String,
    },
}

/// Safe, bounded audit trail entry (never stores keystrokes or private text fields).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuditEvent {
    pub timestamp_ms: u64,
    pub kind: String,
    pub summary: String,
}

/// Read-only status view of the engine state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EngineStatus {
    pub running: bool,
    pub target: Option<WindowTarget>,
    pub snapshot_revision: u64,
    pub window_focused: bool,
    pub visible_control_count: usize,
    pub controls: Vec<ControlItem>,
    pub highlighted_control_ids: Vec<String>,
    pub pending: Option<PendingAction>,
    pub pending_remaining_ms: u64,
    pub recent_events: Vec<AuditEvent>,
}

/// Fail-closed policy result for opt-in on-device voice recognition.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VoicePolicyDecision {
    pub allowed: bool,
    pub reason: String,
}
