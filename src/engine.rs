//! Stateful CueWindow decision engine: observation diffing, command handling,
//! interruption, stale validation, and single-use press confirmation gating.

use std::collections::HashMap;

use crate::intent::{detect_partial_interrupt, parse_command, ParsedIntent, PartialInterrupt};
use crate::matcher::{find_visible_matches, match_unique_visible, UniqueMatch};
use crate::model::{
    sanitize_text, ActionDecision, AuditEvent, CommandSource, ControlItem, EngineStatus,
    PendingAction, RejectReason, SnapshotDiff, VoicePolicyDecision, WindowSnapshot, WindowTarget,
    DEFAULT_CONFIRMATION_TTL_MS, MAX_COMMAND_CHARS,
};

const MAX_AUDIT_EVENTS: usize = 64;
const MAX_CONSUMED_IDS: usize = 256;

/// Stateful, portable decision engine for CueWindow.
#[derive(Debug)]
pub struct CueEngine {
    confirmation_ttl_ms: u64,
    active_target: Option<WindowTarget>,
    latest_snapshot: Option<WindowSnapshot>,
    snapshot_revision: u64,
    next_request_id: u64,
    pending: Option<PendingAction>,
    consumed_request_ids: Vec<u64>,
    highlighted_control_ids: Vec<String>,
    events: Vec<AuditEvent>,
}

impl Default for CueEngine {
    fn default() -> Self {
        Self::new(DEFAULT_CONFIRMATION_TTL_MS)
    }
}

impl CueEngine {
    /// Create a new stopped engine with the given confirmation TTL in milliseconds.
    pub fn new(confirmation_ttl_ms: u64) -> Self {
        let ttl = if confirmation_ttl_ms == 0 {
            DEFAULT_CONFIRMATION_TTL_MS
        } else {
            confirmation_ttl_ms
        };
        Self {
            confirmation_ttl_ms: ttl,
            active_target: None,
            latest_snapshot: None,
            snapshot_revision: 0,
            next_request_id: 1,
            pending: None,
            consumed_request_ids: Vec::new(),
            highlighted_control_ids: Vec::new(),
            events: Vec::new(),
        }
    }

    /// Start observing a single explicitly chosen app/window target.
    pub fn start_session(&mut self, target: WindowTarget, now_ms: u64) -> EngineStatus {
        let sanitized = WindowTarget::sanitized(
            target.window_id,
            target.window_title,
            target.app_name,
            target.app_pid,
            target.is_demo,
        );
        self.invalidate_pending_if_any();
        self.highlighted_control_ids.clear();
        self.latest_snapshot = None;
        self.snapshot_revision = 0;

        let summary = format!(
            "Started observing {} — {} ({})",
            sanitized.app_name,
            sanitized.window_title,
            if sanitized.is_demo { "demo" } else { "live" }
        );
        self.active_target = Some(sanitized);
        self.push_event(now_ms, "session_started", summary);
        self.status(now_ms)
    }

    /// Stop observing immediately and invalidate any pending confirmation.
    pub fn stop_session(&mut self, now_ms: u64) -> EngineStatus {
        let had_pending = self.invalidate_pending_if_any();
        self.active_target = None;
        self.latest_snapshot = None;
        self.highlighted_control_ids.clear();
        let summary = if had_pending {
            "Stopped session and cancelled pending press".to_string()
        } else {
            "Stopped session".to_string()
        };
        self.push_event(now_ms, "session_stopped", summary);
        self.status(now_ms)
    }

    /// Ingest a fresh snapshot of the observed window's visible pressable controls.
    ///
    /// Refreshes internal state and increments `snapshot_revision` only when controls,
    /// focus state, or target metadata actually changed. Automatically invalidates any
    /// pending confirmation if the target window switched, lost focus, or mutated.
    pub fn ingest_snapshot(&mut self, snapshot: WindowSnapshot) -> SnapshotDiff {
        let Some(target) = self.active_target.clone() else {
            return SnapshotDiff {
                changed: false,
                revision: self.snapshot_revision,
                added_count: 0,
                removed_count: 0,
                updated_count: 0,
                visible_count: 0,
                pending_invalidated: false,
                invalidation_reason: Some(RejectReason::SessionStopped),
                message: "Session is stopped".to_string(),
            };
        };

        let clean = snapshot.sanitized();
        let visible_count = clean.controls.iter().filter(|c| c.visible).count();

        let (added_count, removed_count, updated_count, changed) =
            diff_snapshots(self.latest_snapshot.as_ref(), &clean);

        if changed {
            self.snapshot_revision = self.snapshot_revision.saturating_add(1);
        }

        // Prune highlights that no longer exist in the snapshot.
        if !self.highlighted_control_ids.is_empty() {
            self.highlighted_control_ids
                .retain(|id| clean.controls.iter().any(|c| c.visible && c.id == *id));
        }

        // Proactively validate any active pending action against the newly observed state.
        let mut pending_invalidated = false;
        let mut invalidation_reason = None;
        if let Some(pending) = self.pending.clone() {
            if let Err((reason, msg)) =
                validate_pending_against_snapshot(&target, &pending, &clean, clean.captured_at_ms)
            {
                self.invalidate_pending_if_any();
                pending_invalidated = true;
                invalidation_reason = Some(reason);
                self.push_event(
                    clean.captured_at_ms,
                    "pending_invalidated",
                    format!("Pending '{}' invalidated: {}", pending.control_label, msg),
                );
            }
        }

        let message = if pending_invalidated {
            format!(
                "Snapshot rev {} invalidated pending action ({})",
                self.snapshot_revision,
                invalidation_reason.map_or("unknown", RejectReason::code)
            )
        } else if changed {
            format!(
                "Refreshed rev {}: {} visible (+{} -{} ~{})",
                self.snapshot_revision, visible_count, added_count, removed_count, updated_count
            )
        } else {
            format!(
                "Unchanged rev {} ({} visible)",
                self.snapshot_revision, visible_count
            )
        };

        if changed {
            self.push_event(clean.captured_at_ms, "snapshot_changed", message.clone());
        }

        self.latest_snapshot = Some(clean);

        SnapshotDiff {
            changed,
            revision: self.snapshot_revision,
            added_count,
            removed_count,
            updated_count,
            visible_count,
            pending_invalidated,
            invalidation_reason,
            message,
        }
    }

    /// Inspect an in-flight partial speech transcript for immediate stop/cancel interruption.
    pub fn ingest_partial_transcript(&mut self, partial: &str, now_ms: u64) -> ActionDecision {
        if let Some(PartialInterrupt::Cancel { cue }) = detect_partial_interrupt(partial) {
            return self.cancel(&format!("voice partial '{cue}'"), now_ms);
        }
        ActionDecision::NoOp {
            message: "Partial transcript did not trigger cancellation".to_string(),
        }
    }

    /// Cancel any active pending confirmation immediately (voice interrupt, typed command, or button).
    pub fn cancel(&mut self, reason: &str, now_ms: u64) -> ActionDecision {
        let clean_reason = sanitize_text(reason, 80);
        let cancelled_request_id = self.pending.as_ref().map(|p| p.request_id);
        let cancelled_label = self.pending.as_ref().map(|p| p.control_label.clone());
        if let Some(id) = cancelled_request_id {
            self.record_consumed(id);
            self.pending = None;
        }
        self.highlighted_control_ids.clear();

        let summary = match cancelled_label {
            Some(label) => format!("Cancelled pending '{}' ({})", label, clean_reason),
            None => format!("Cancel acknowledged ({})", clean_reason),
        };
        self.push_event(now_ms, "cancelled", summary);

        ActionDecision::Cancelled {
            cancelled_request_id,
            reason: clean_reason,
        }
    }

    /// Handle a finalized typed or voice command (`show`, `list`, `press`, `instead`, `stop`/`cancel`).
    pub fn submit_command(
        &mut self,
        raw_text: &str,
        source: CommandSource,
        now_ms: u64,
    ) -> ActionDecision {
        // Expire stale pending requests before handling a new command.
        self.expire_pending_if_needed(now_ms);

        match parse_command(raw_text) {
            ParsedIntent::Empty => ActionDecision::NoOp {
                message: "Empty command".to_string(),
            },
            ParsedIntent::Cancel => self.cancel(&format!("{} command", source.as_str()), now_ms),
            ParsedIntent::List => self.handle_list(now_ms),
            ParsedIntent::Show(query) => self.handle_show(&query, now_ms),
            ParsedIntent::Press(query) => self.handle_stage_press(&query, false, source, now_ms),
            ParsedIntent::Instead(query) => self.handle_stage_press(&query, true, source, now_ms),
            ParsedIntent::Unrecognized(text) => {
                let preview = sanitize_text(&text, MAX_COMMAND_CHARS);
                self.push_event(
                    now_ms,
                    "unrecognized",
                    format!("Unrecognized {} command", source.as_str()),
                );
                ActionDecision::Rejected {
                    reason: RejectReason::UnrecognizedCommand,
                    message: format!(
                        "Unrecognized command '{}'. Try: show <label>, press <label>, instead <label>, list, or stop.",
                        preview
                    ),
                    candidates: Vec::new(),
                }
            }
        }
    }

    /// Validate a separate physical confirmation against a fresh snapshot captured at press time.
    ///
    /// Returns `ActionDecision::ExecutePress` ONLY if the session is active, the request ID is
    /// current and unconsumed, the TTL has not elapsed, the exact same window is focused and
    /// active, and the exact same control identity/label is still visible, enabled, and uniquely
    /// matched in the fresh snapshot.
    pub fn confirm_press(
        &mut self,
        request_id: u64,
        fresh_snapshot: WindowSnapshot,
        now_ms: u64,
    ) -> ActionDecision {
        let Some(target) = self.active_target.clone() else {
            return self.reject_confirm(
                RejectReason::SessionStopped,
                "Cannot confirm press: session is stopped.".to_string(),
                Vec::new(),
                now_ms,
                true,
            );
        };

        if self.consumed_request_ids.contains(&request_id) {
            return self.reject_confirm(
                RejectReason::DuplicateOrConsumed,
                format!("Request #{request_id} was already used or superseded."),
                Vec::new(),
                now_ms,
                false,
            );
        }

        let Some(pending) = self.pending.clone() else {
            return self.reject_confirm(
                RejectReason::NoPendingAction,
                "No pending action is awaiting confirmation.".to_string(),
                Vec::new(),
                now_ms,
                false,
            );
        };

        if pending.request_id != request_id {
            return self.reject_confirm(
                RejectReason::RequestIdMismatch,
                format!(
                    "Request #{request_id} does not match current pending request #{}.",
                    pending.request_id
                ),
                Vec::new(),
                now_ms,
                false,
            );
        }

        let clean = fresh_snapshot.sanitized();

        if let Err((reason, msg)) =
            validate_pending_against_snapshot(&target, &pending, &clean, now_ms)
        {
            self.invalidate_pending_if_any();
            self.latest_snapshot = Some(clean);
            return self.reject_confirm(reason, msg, Vec::new(), now_ms, true);
        }

        // All invariants verified — consume request ID immediately so it can never fire twice.
        self.pending = None;
        self.record_consumed(request_id);
        self.highlighted_control_ids = vec![pending.control_id.clone()];
        self.latest_snapshot = Some(clean);
        self.push_event(
            now_ms,
            "press_approved",
            format!(
                "Approved single AXPress for '{}' ({}) in {}",
                pending.control_label, pending.control_role, pending.window_title
            ),
        );

        ActionDecision::ExecutePress {
            request_id,
            window_id: pending.window_id,
            control_id: pending.control_id,
            control_label: pending.control_label,
            control_role: pending.control_role,
        }
    }

    /// Evaluate the fail-closed on-device voice opt-in policy.
    pub fn evaluate_voice_policy(
        recognizer_available: bool,
        supports_on_device: bool,
        speech_authorized: bool,
        mic_authorized: bool,
    ) -> VoicePolicyDecision {
        if !speech_authorized {
            return VoicePolicyDecision {
                allowed: false,
                reason: "Speech recognition permission not granted; voice stays off.".to_string(),
            };
        }
        if !mic_authorized {
            return VoicePolicyDecision {
                allowed: false,
                reason: "Microphone permission not granted; voice stays off.".to_string(),
            };
        }
        if !recognizer_available {
            return VoicePolicyDecision {
                allowed: false,
                reason: "Apple Speech recognizer is unavailable on this Mac; voice stays off."
                    .to_string(),
            };
        }
        if !supports_on_device {
            return VoicePolicyDecision {
                allowed: false,
                reason:
                    "On-device Apple Speech recognition is unavailable; cloud fallback is disabled."
                        .to_string(),
            };
        }
        VoicePolicyDecision {
            allowed: true,
            reason: "Apple on-device speech recognition is ready.".to_string(),
        }
    }

    /// Current read-only snapshot of engine status for UI rendering and tests.
    pub fn status(&self, now_ms: u64) -> EngineStatus {
        let (window_focused, controls) = match &self.latest_snapshot {
            Some(snap) => (snap.window_focused, snap.controls.clone()),
            None => (false, Vec::new()),
        };
        let visible_control_count = controls.iter().filter(|c| c.visible).count();
        let active_pending = self
            .pending
            .as_ref()
            .filter(|p| now_ms <= p.expires_at_ms)
            .cloned();
        let pending_remaining_ms = active_pending
            .as_ref()
            .map_or(0, |p| p.expires_at_ms.saturating_sub(now_ms));

        EngineStatus {
            running: self.active_target.is_some(),
            target: self.active_target.clone(),
            snapshot_revision: self.snapshot_revision,
            window_focused,
            visible_control_count,
            controls,
            highlighted_control_ids: self.highlighted_control_ids.clone(),
            pending: active_pending,
            pending_remaining_ms,
            recent_events: self.events.clone(),
        }
    }

    fn handle_list(&mut self, now_ms: u64) -> ActionDecision {
        if self.active_target.is_none() {
            return ActionDecision::Rejected {
                reason: RejectReason::SessionStopped,
                message: "Start observing a window first.".to_string(),
                candidates: Vec::new(),
            };
        }
        let Some(snapshot) = &self.latest_snapshot else {
            return ActionDecision::Rejected {
                reason: RejectReason::NoSnapshot,
                message: "No control snapshot observed yet.".to_string(),
                candidates: Vec::new(),
            };
        };

        let visible: Vec<ControlItem> = snapshot
            .controls
            .iter()
            .filter(|c| c.visible)
            .cloned()
            .collect();
        self.highlighted_control_ids.clear();
        self.push_event(
            now_ms,
            "listed",
            format!("Listed {} visible control(s)", visible.len()),
        );
        ActionDecision::Listed { controls: visible }
    }

    fn handle_show(&mut self, query: &str, now_ms: u64) -> ActionDecision {
        if self.active_target.is_none() {
            return ActionDecision::Rejected {
                reason: RejectReason::SessionStopped,
                message: "Start observing a window first.".to_string(),
                candidates: Vec::new(),
            };
        }
        let Some(snapshot) = &self.latest_snapshot else {
            return ActionDecision::Rejected {
                reason: RejectReason::NoSnapshot,
                message: "No control snapshot observed yet.".to_string(),
                candidates: Vec::new(),
            };
        };

        let clean_query = sanitize_text(query, MAX_COMMAND_CHARS);
        if clean_query.is_empty() {
            return self.handle_list(now_ms);
        }

        let matches: Vec<ControlItem> = find_visible_matches(&snapshot.controls, &clean_query)
            .into_iter()
            .map(|(ctrl, _)| ctrl)
            .collect();

        if matches.is_empty() {
            self.highlighted_control_ids.clear();
            return ActionDecision::Rejected {
                reason: RejectReason::NoMatchingControl,
                message: format!("No visible control matches '{}'.", clean_query),
                candidates: Vec::new(),
            };
        }

        self.highlighted_control_ids = matches.iter().map(|c| c.id.clone()).collect();
        self.push_event(
            now_ms,
            "highlighted",
            format!(
                "Highlighted {} match(es) for '{}'",
                matches.len(),
                clean_query
            ),
        );
        ActionDecision::Highlighted {
            query: clean_query,
            matches,
        }
    }

    fn handle_stage_press(
        &mut self,
        query: &str,
        is_redirection: bool,
        source: CommandSource,
        now_ms: u64,
    ) -> ActionDecision {
        // For `instead <label>`, always fail closed on any prior pending request first so
        // an invalid redirection never leaves an unwanted old action armed.
        let replaced_request_id = if is_redirection {
            self.pending.take().map(|old| {
                self.record_consumed(old.request_id);
                old.request_id
            })
        } else {
            None
        };

        let Some(target) = self.active_target.clone() else {
            return ActionDecision::Rejected {
                reason: RejectReason::SessionStopped,
                message: "Start observing a window before requesting a press.".to_string(),
                candidates: Vec::new(),
            };
        };

        let Some(snapshot) = self.latest_snapshot.clone() else {
            return ActionDecision::Rejected {
                reason: RejectReason::NoSnapshot,
                message: "Waiting for initial control snapshot from selected window.".to_string(),
                candidates: Vec::new(),
            };
        };

        let clean_query = sanitize_text(query, MAX_COMMAND_CHARS);
        if clean_query.is_empty() {
            return ActionDecision::Rejected {
                reason: RejectReason::EmptyQuery,
                message: "Specify a visible button label to press.".to_string(),
                candidates: Vec::new(),
            };
        }

        if snapshot.window_id != target.window_id || snapshot.app_pid != target.app_pid {
            return ActionDecision::Rejected {
                reason: RejectReason::WindowSwitched,
                message: "Observed snapshot does not match the selected target window.".to_string(),
                candidates: Vec::new(),
            };
        }

        if !snapshot.frontmost_window_id.is_empty()
            && snapshot.frontmost_window_id != target.window_id
        {
            return ActionDecision::Rejected {
                reason: RejectReason::WindowSwitched,
                message: "Selected window is not the frontmost window; bring it to front first."
                    .to_string(),
                candidates: Vec::new(),
            };
        }

        if !snapshot.window_focused {
            return ActionDecision::Rejected {
                reason: RejectReason::FocusLost,
                message: "Selected window does not currently have focus.".to_string(),
                candidates: Vec::new(),
            };
        }

        match match_unique_visible(&snapshot.controls, &clean_query) {
            UniqueMatch::None => ActionDecision::Rejected {
                reason: RejectReason::NoMatchingControl,
                message: format!("No visible control matches '{}'.", clean_query),
                candidates: Vec::new(),
            },
            UniqueMatch::Ambiguous { candidates } => {
                self.highlighted_control_ids = candidates.iter().map(|c| c.id.clone()).collect();
                let labels: Vec<&str> = candidates.iter().map(|c| c.label.as_str()).collect();
                ActionDecision::Rejected {
                    reason: RejectReason::AmbiguousMatch,
                    message: format!(
                        "Ambiguous label '{}' matches {} controls: {}.",
                        clean_query,
                        candidates.len(),
                        labels.join(", ")
                    ),
                    candidates,
                }
            }
            UniqueMatch::Matched { control, .. } => {
                if !control.enabled {
                    self.highlighted_control_ids = vec![control.id.clone()];
                    return ActionDecision::Rejected {
                        reason: RejectReason::ControlDisabled,
                        message: format!("Control '{}' is currently disabled.", control.label),
                        candidates: vec![control],
                    };
                }

                // If `press <label>` arrived while another pending action existed, supersede it safely.
                let final_replaced = replaced_request_id.or_else(|| {
                    self.pending.take().map(|old| {
                        self.record_consumed(old.request_id);
                        old.request_id
                    })
                });

                let request_id = self.next_request_id;
                self.next_request_id = self.next_request_id.saturating_add(1);

                let pending = PendingAction {
                    request_id,
                    snapshot_revision: self.snapshot_revision,
                    window_id: target.window_id,
                    window_title: target.window_title,
                    app_pid: target.app_pid,
                    control_id: control.id.clone(),
                    control_label: control.label.clone(),
                    control_role: control.role.clone(),
                    query_label: clean_query,
                    created_at_ms: now_ms,
                    expires_at_ms: now_ms.saturating_add(self.confirmation_ttl_ms),
                };

                self.highlighted_control_ids = vec![control.id];
                self.pending = Some(pending.clone());

                let verb = if final_replaced.is_some() {
                    "Redirected"
                } else {
                    "Staged"
                };
                self.push_event(
                    now_ms,
                    if final_replaced.is_some() {
                        "pending_redirected"
                    } else {
                        "pending_created"
                    },
                    format!(
                        "{} #{} '{}' ({}) via {} — awaiting physical confirmation",
                        verb,
                        pending.request_id,
                        pending.control_label,
                        pending.control_role,
                        source.as_str()
                    ),
                );

                ActionDecision::PendingCreated {
                    pending,
                    replaced_request_id: final_replaced,
                }
            }
        }
    }

    fn expire_pending_if_needed(&mut self, now_ms: u64) {
        if let Some(pending) = &self.pending {
            if now_ms > pending.expires_at_ms {
                let expired_id = pending.request_id;
                let expired_label = pending.control_label.clone();
                self.pending = None;
                self.record_consumed(expired_id);
                self.push_event(
                    now_ms,
                    "pending_expired",
                    format!("Pending #{} '{}' expired", expired_id, expired_label),
                );
            }
        }
    }

    fn invalidate_pending_if_any(&mut self) -> bool {
        if let Some(old) = self.pending.take() {
            self.record_consumed(old.request_id);
            true
        } else {
            false
        }
    }

    fn record_consumed(&mut self, request_id: u64) {
        if !self.consumed_request_ids.contains(&request_id) {
            if self.consumed_request_ids.len() >= MAX_CONSUMED_IDS {
                self.consumed_request_ids.remove(0);
            }
            self.consumed_request_ids.push(request_id);
        }
    }

    fn reject_confirm(
        &mut self,
        reason: RejectReason,
        message: String,
        candidates: Vec<ControlItem>,
        now_ms: u64,
        log_event: bool,
    ) -> ActionDecision {
        if log_event {
            self.push_event(
                now_ms,
                "press_rejected",
                format!("Rejected ({}): {}", reason.code(), message),
            );
        }
        ActionDecision::Rejected {
            reason,
            message,
            candidates,
        }
    }

    fn push_event(&mut self, timestamp_ms: u64, kind: &str, summary: String) {
        if self.events.len() >= MAX_AUDIT_EVENTS {
            self.events.remove(0);
        }
        self.events.push(AuditEvent {
            timestamp_ms,
            kind: kind.to_string(),
            summary: sanitize_text(&summary, 220),
        });
    }
}

fn validate_pending_against_snapshot(
    target: &WindowTarget,
    pending: &PendingAction,
    snapshot: &WindowSnapshot,
    now_ms: u64,
) -> Result<(), (RejectReason, String)> {
    if now_ms > pending.expires_at_ms {
        return Err((
            RejectReason::Expired,
            format!(
                "Pending press for '{}' expired before confirmation.",
                pending.control_label
            ),
        ));
    }

    if snapshot.window_id != pending.window_id
        || snapshot.window_id != target.window_id
        || snapshot.app_pid != pending.app_pid
    {
        return Err((
            RejectReason::WindowSwitched,
            "Target window changed since press was requested.".to_string(),
        ));
    }

    if !snapshot.frontmost_window_id.is_empty() && snapshot.frontmost_window_id != pending.window_id
    {
        return Err((
            RejectReason::WindowSwitched,
            "Another window became frontmost; refusing stale press.".to_string(),
        ));
    }

    if !snapshot.window_focused {
        return Err((
            RejectReason::FocusLost,
            "Selected target window lost focus; refusing press.".to_string(),
        ));
    }

    // Locate the exact same control identity.
    let Some(found) = snapshot
        .controls
        .iter()
        .find(|c| c.id == pending.control_id)
    else {
        // Distinguish identity replacement (same label, different control ID) from disappearance.
        let label_elsewhere = snapshot
            .controls
            .iter()
            .any(|c| c.visible && c.label == pending.control_label);
        if label_elsewhere {
            return Err((
                RejectReason::ControlIdentityChanged,
                format!(
                    "Control '{}' now belongs to a different element identity; re-request press.",
                    pending.control_label
                ),
            ));
        }
        return Err((
            RejectReason::ControlMissing,
            format!(
                "Control '{}' is no longer present in the target window.",
                pending.control_label
            ),
        ));
    };

    if !found.visible {
        return Err((
            RejectReason::ControlHidden,
            format!("Control '{}' is no longer visible.", pending.control_label),
        ));
    }

    if !found.enabled {
        return Err((
            RejectReason::ControlDisabled,
            format!("Control '{}' became disabled.", pending.control_label),
        ));
    }

    if found.label != pending.control_label {
        return Err((
            RejectReason::ControlLabelChanged,
            format!(
                "Control label changed from '{}' to '{}'; refusing press.",
                pending.control_label, found.label
            ),
        ));
    }

    // Re-verify unique match for both the exact control label and the original query.
    match match_unique_visible(&snapshot.controls, &pending.control_label) {
        UniqueMatch::Matched { control, .. } if control.id == pending.control_id => {}
        UniqueMatch::Ambiguous { .. } => {
            return Err((
                RejectReason::AmbiguousMatch,
                format!(
                    "Label '{}' is no longer unique in the target window.",
                    pending.control_label
                ),
            ));
        }
        _ => {
            return Err((
                RejectReason::ControlIdentityChanged,
                format!(
                    "Exact label '{}' no longer resolves uniquely to the same control.",
                    pending.control_label
                ),
            ));
        }
    }

    match match_unique_visible(&snapshot.controls, &pending.query_label) {
        UniqueMatch::Matched { control, .. } if control.id == pending.control_id => {}
        UniqueMatch::Ambiguous { .. } => {
            return Err((
                RejectReason::AmbiguousMatch,
                format!(
                    "Query '{}' became ambiguous in the target window.",
                    pending.query_label
                ),
            ));
        }
        _ => {
            return Err((
                RejectReason::ControlIdentityChanged,
                format!(
                    "Query '{}' no longer resolves to the same control.",
                    pending.query_label
                ),
            ));
        }
    }

    Ok(())
}

fn diff_snapshots(
    prev: Option<&WindowSnapshot>,
    next: &WindowSnapshot,
) -> (usize, usize, usize, bool) {
    let Some(prev) = prev else {
        return (next.controls.len(), 0, 0, true);
    };

    let mut prev_map: HashMap<&str, &ControlItem> = HashMap::with_capacity(prev.controls.len());
    for c in &prev.controls {
        prev_map.insert(c.id.as_str(), c);
    }

    let mut next_map: HashMap<&str, &ControlItem> = HashMap::with_capacity(next.controls.len());
    for c in &next.controls {
        next_map.insert(c.id.as_str(), c);
    }

    let mut added = 0usize;
    let mut updated = 0usize;
    for (id, next_ctrl) in &next_map {
        match prev_map.get(id) {
            None => added += 1,
            Some(prev_ctrl) if *prev_ctrl != *next_ctrl => updated += 1,
            Some(_) => {}
        }
    }

    let removed = prev_map
        .keys()
        .filter(|id| !next_map.contains_key(*id))
        .count();

    let meta_changed = prev.window_id != next.window_id
        || prev.window_title != next.window_title
        || prev.app_pid != next.app_pid
        || prev.window_focused != next.window_focused
        || prev.frontmost_window_id != next.frontmost_window_id
        || prev.controls != next.controls;

    (added, removed, updated, meta_changed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo_target() -> WindowTarget {
        WindowTarget::sanitized(
            "demo:desk-1",
            "Studio Release Desk",
            "CueWindow Demo",
            0,
            true,
        )
    }

    fn ctrl(id: &str, label: &str, enabled: bool) -> ControlItem {
        ControlItem::sanitized(id, label, "AXButton", enabled, true)
    }

    fn demo_snapshot(controls: Vec<ControlItem>, focused: bool, now_ms: u64) -> WindowSnapshot {
        WindowSnapshot {
            window_id: "demo:desk-1".to_string(),
            window_title: "Studio Release Desk".to_string(),
            app_name: "CueWindow Demo".to_string(),
            app_pid: 0,
            window_focused: focused,
            frontmost_window_id: if focused {
                "demo:desk-1".to_string()
            } else {
                "other:browser-9".to_string()
            },
            controls,
            captured_at_ms: now_ms,
        }
    }

    fn default_controls() -> Vec<ControlItem> {
        vec![
            ctrl("btn-export", "Export Mix", true),
            ctrl("btn-mute", "Mute Bus", true),
            ctrl("btn-save", "Save Draft", true),
            ctrl("btn-deploy", "Deploy Staging", false),
        ]
    }

    #[test]
    fn snapshot_diff_only_increments_revision_on_change() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 100);

        let d1 = engine.ingest_snapshot(demo_snapshot(default_controls(), true, 110));
        assert!(d1.changed);
        assert_eq!(d1.revision, 1);
        assert_eq!(d1.added_count, 4);

        let d2 = engine.ingest_snapshot(demo_snapshot(default_controls(), true, 200));
        assert!(!d2.changed);
        assert_eq!(d2.revision, 1);

        let mut updated = default_controls();
        updated[3].enabled = true;
        let d3 = engine.ingest_snapshot(demo_snapshot(updated, true, 300));
        assert!(d3.changed);
        assert_eq!(d3.revision, 2);
        assert_eq!(d3.updated_count, 1);
    }

    #[test]
    fn show_press_instead_confirm_and_reject_duplicate() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 1_000);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 1_050));

        // Show highlights without staging a press.
        match engine.submit_command("show export", CommandSource::Typed, 1_100) {
            ActionDecision::Highlighted { matches, .. } => {
                assert_eq!(matches.len(), 1);
                assert_eq!(matches[0].id, "btn-export");
            }
            other => panic!("expected Highlighted, got {other:?}"),
        }
        assert!(engine.status(1_100).pending.is_none());

        // Press stages confirmation #1.
        let req1 = match engine.submit_command("press Export Mix", CommandSource::VoiceFinal, 1_200)
        {
            ActionDecision::PendingCreated {
                pending,
                replaced_request_id,
            } => {
                assert_eq!(pending.control_id, "btn-export");
                assert_eq!(replaced_request_id, None);
                pending.request_id
            }
            other => panic!("expected PendingCreated, got {other:?}"),
        };

        // Instead redirects to Mute Bus, superseding #1.
        let req2 = match engine.submit_command("instead Mute Bus", CommandSource::VoiceFinal, 1_300)
        {
            ActionDecision::PendingCreated {
                pending,
                replaced_request_id,
            } => {
                assert_eq!(pending.control_id, "btn-mute");
                assert_eq!(replaced_request_id, Some(req1));
                pending.request_id
            }
            other => panic!("expected redirected PendingCreated, got {other:?}"),
        };

        // Old request #1 is rejected as consumed/superseded.
        let old_confirm =
            engine.confirm_press(req1, demo_snapshot(default_controls(), true, 1_350), 1_350);
        assert!(matches!(
            old_confirm,
            ActionDecision::Rejected {
                reason: RejectReason::DuplicateOrConsumed,
                ..
            }
        ));

        // Confirming #2 succeeds once.
        let ok = engine.confirm_press(req2, demo_snapshot(default_controls(), true, 1_400), 1_400);
        assert_eq!(
            ok,
            ActionDecision::ExecutePress {
                request_id: req2,
                window_id: "demo:desk-1".to_string(),
                control_id: "btn-mute".to_string(),
                control_label: "Mute Bus".to_string(),
                control_role: "AXButton".to_string(),
            }
        );

        // Second confirm of #2 is rejected as duplicate.
        let dup = engine.confirm_press(req2, demo_snapshot(default_controls(), true, 1_450), 1_450);
        assert!(matches!(
            dup,
            ActionDecision::Rejected {
                reason: RejectReason::DuplicateOrConsumed,
                ..
            }
        ));
    }

    #[test]
    fn partial_voice_stop_cancels_immediately() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 100);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 120));

        let req = match engine.submit_command("press Save Draft", CommandSource::VoiceFinal, 150) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            other => panic!("expected pending, got {other:?}"),
        };

        let cancelled = engine.ingest_partial_transcript("stop", 180);
        assert!(matches!(
            cancelled,
            ActionDecision::Cancelled {
                cancelled_request_id: Some(id),
                ..
            } if id == req
        ));
        assert!(engine.status(190).pending.is_none());

        let after_cancel =
            engine.confirm_press(req, demo_snapshot(default_controls(), true, 200), 200);
        assert!(matches!(
            after_cancel,
            ActionDecision::Rejected {
                reason: RejectReason::DuplicateOrConsumed,
                ..
            }
        ));
    }

    #[test]
    fn confirm_rejects_stale_label_identity_disabled_focus_window_ambiguous_and_expiry() {
        // 1. Label changed under same ID
        let mut engine = CueEngine::new(5_000);
        engine.start_session(demo_target(), 1_000);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 1_010));
        let req = match engine.submit_command("press Export Mix", CommandSource::Typed, 1_020) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let mut renamed = default_controls();
        renamed[0].label = "Delete Mix".to_string();
        let res = engine.confirm_press(req, demo_snapshot(renamed, true, 1_050), 1_050);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::ControlLabelChanged,
                ..
            }
        ));

        // 2. Identity changed (same label, new control ID)
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 1_990));
        let req = match engine.submit_command("press Export Mix", CommandSource::Typed, 2_000) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let mut re_id = default_controls();
        re_id[0].id = "btn-export-v2".to_string();
        let res = engine.confirm_press(req, demo_snapshot(re_id, true, 2_050), 2_050);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::ControlIdentityChanged,
                ..
            }
        ));

        // 3. Control disabled at confirm time
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 2_100));
        let req = match engine.submit_command("press Mute Bus", CommandSource::Typed, 2_110) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let mut disabled = default_controls();
        disabled[1].enabled = false;
        let res = engine.confirm_press(req, demo_snapshot(disabled, true, 2_150), 2_150);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::ControlDisabled,
                ..
            }
        ));

        // 4. Focus lost at confirm time (same frontmost blank, unfocused)
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 2_200));
        let req = match engine.submit_command("press Save Draft", CommandSource::Typed, 2_210) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let mut unfocused = demo_snapshot(default_controls(), false, 2_250);
        unfocused.frontmost_window_id.clear();
        let res = engine.confirm_press(req, unfocused, 2_250);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::FocusLost,
                ..
            }
        ));

        // 5. Switched frontmost window
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 2_300));
        let req = match engine.submit_command("press Save Draft", CommandSource::Typed, 2_310) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let res = engine.confirm_press(req, demo_snapshot(default_controls(), false, 2_350), 2_350);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::WindowSwitched,
                ..
            }
        ));

        // 6. Newly introduced duplicate label -> ambiguous
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 2_400));
        let req = match engine.submit_command("press Save Draft", CommandSource::Typed, 2_410) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let mut dup_controls = default_controls();
        dup_controls.push(ctrl("btn-save-copy", "Save Draft", true));
        let res = engine.confirm_press(req, demo_snapshot(dup_controls, true, 2_450), 2_450);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::AmbiguousMatch,
                ..
            }
        ));

        // 7. Expired TTL
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 2_500));
        let req = match engine.submit_command("press Save Draft", CommandSource::Typed, 2_510) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        let res = engine.confirm_press(req, demo_snapshot(default_controls(), true, 8_000), 8_000);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::Expired,
                ..
            }
        ));
    }

    #[test]
    fn failed_instead_clears_previous_pending_action() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 100);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 110));

        let req = match engine.submit_command("press Export Mix", CommandSource::Typed, 120) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            _ => panic!("expected pending"),
        };
        assert!(engine.status(125).pending.is_some());

        let rejected = engine.submit_command("instead Nonexistent", CommandSource::Typed, 130);
        assert!(matches!(
            rejected,
            ActionDecision::Rejected {
                reason: RejectReason::NoMatchingControl,
                ..
            }
        ));
        // Previous pending request MUST have been cleared & invalidated.
        assert!(engine.status(135).pending.is_none());
        let old_try = engine.confirm_press(req, demo_snapshot(default_controls(), true, 140), 140);
        assert!(matches!(
            old_try,
            ActionDecision::Rejected {
                reason: RejectReason::DuplicateOrConsumed,
                ..
            }
        ));
    }

    #[test]
    fn voice_policy_fails_closed() {
        assert!(!CueEngine::evaluate_voice_policy(true, false, true, true).allowed);
        assert!(!CueEngine::evaluate_voice_policy(false, true, true, true).allowed);
        assert!(!CueEngine::evaluate_voice_policy(true, true, false, true).allowed);
        assert!(!CueEngine::evaluate_voice_policy(true, true, true, false).allowed);
        assert!(CueEngine::evaluate_voice_policy(true, true, true, true).allowed);
    }

    #[test]
    fn snapshot_change_proactively_invalidates_pending_action() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 100);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 110));

        let req = match engine.submit_command("press Export Mix", CommandSource::Typed, 120) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            other => panic!("expected pending, got {other:?}"),
        };

        // Target control disappears during continuous observation.
        let mut shrunk = default_controls();
        shrunk.remove(0);
        let diff = engine.ingest_snapshot(demo_snapshot(shrunk, true, 150));
        assert!(diff.pending_invalidated);
        assert_eq!(diff.invalidation_reason, Some(RejectReason::ControlMissing));
        assert!(engine.status(160).pending.is_none());

        // Attempting to confirm the invalidated request fails cleanly.
        let res = engine.confirm_press(req, demo_snapshot(default_controls(), true, 170), 170);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::DuplicateOrConsumed,
                ..
            }
        ));
    }

    #[test]
    fn stop_session_rejects_pending_confirmation() {
        let mut engine = CueEngine::new(15_000);
        engine.start_session(demo_target(), 100);
        engine.ingest_snapshot(demo_snapshot(default_controls(), true, 110));

        let req = match engine.submit_command("press Save Draft", CommandSource::Typed, 120) {
            ActionDecision::PendingCreated { pending, .. } => pending.request_id,
            other => panic!("expected pending, got {other:?}"),
        };

        let stopped = engine.stop_session(130);
        assert!(!stopped.running);
        assert!(stopped.pending.is_none());

        let res = engine.confirm_press(req, demo_snapshot(default_controls(), true, 140), 140);
        assert!(matches!(
            res,
            ActionDecision::Rejected {
                reason: RejectReason::SessionStopped,
                ..
            }
        ));
    }
}
