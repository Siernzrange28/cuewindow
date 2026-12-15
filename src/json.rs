//! Zero-dependency RFC 8259 JSON encoder for FFI outputs.

use std::fmt::Write as _;

use crate::model::{
    ActionDecision, AuditEvent, ControlItem, EngineStatus, PendingAction, SnapshotDiff,
    VoicePolicyDecision, WindowTarget,
};

/// Escape a UTF-8 string into a valid JSON string literal including surrounding quotes.
pub fn json_str(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 2);
    out.push('"');
    for ch in raw.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0C}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn json_opt_str(val: Option<&str>) -> String {
    match val {
        Some(s) => json_str(s),
        None => "null".to_string(),
    }
}

fn json_opt_u64(val: Option<u64>) -> String {
    match val {
        Some(n) => n.to_string(),
        None => "null".to_string(),
    }
}

fn encode_control(c: &ControlItem) -> String {
    format!(
        "{{\"id\":{},\"label\":{},\"role\":{},\"enabled\":{},\"visible\":{}}}",
        json_str(&c.id),
        json_str(&c.label),
        json_str(&c.role),
        c.enabled,
        c.visible
    )
}

fn encode_controls(items: &[ControlItem]) -> String {
    let parts: Vec<String> = items.iter().map(encode_control).collect();
    format!("[{}]", parts.join(","))
}

fn encode_string_list(items: &[String]) -> String {
    let parts: Vec<String> = items.iter().map(|s| json_str(s)).collect();
    format!("[{}]", parts.join(","))
}

fn encode_target(t: &WindowTarget) -> String {
    format!(
        "{{\"window_id\":{},\"window_title\":{},\"app_name\":{},\"app_pid\":{},\"is_demo\":{}}}",
        json_str(&t.window_id),
        json_str(&t.window_title),
        json_str(&t.app_name),
        t.app_pid,
        t.is_demo
    )
}

fn encode_pending(p: &PendingAction) -> String {
    format!(
        "{{\"request_id\":{},\"snapshot_revision\":{},\"window_id\":{},\"window_title\":{},\"app_pid\":{},\"control_id\":{},\"control_label\":{},\"control_role\":{},\"query_label\":{},\"created_at_ms\":{},\"expires_at_ms\":{}}}",
        p.request_id,
        p.snapshot_revision,
        json_str(&p.window_id),
        json_str(&p.window_title),
        p.app_pid,
        json_str(&p.control_id),
        json_str(&p.control_label),
        json_str(&p.control_role),
        json_str(&p.query_label),
        p.created_at_ms,
        p.expires_at_ms
    )
}

fn encode_event(e: &AuditEvent) -> String {
    format!(
        "{{\"timestamp_ms\":{},\"kind\":{},\"summary\":{}}}",
        e.timestamp_ms,
        json_str(&e.kind),
        json_str(&e.summary)
    )
}

pub fn encode_snapshot_diff(diff: &SnapshotDiff) -> String {
    format!(
        "{{\"changed\":{},\"revision\":{},\"added_count\":{},\"removed_count\":{},\"updated_count\":{},\"visible_count\":{},\"pending_invalidated\":{},\"invalidation_reason\":{},\"message\":{}}}",
        diff.changed,
        diff.revision,
        diff.added_count,
        diff.removed_count,
        diff.updated_count,
        diff.visible_count,
        diff.pending_invalidated,
        json_opt_str(diff.invalidation_reason.map(|r| r.code())),
        json_str(&diff.message)
    )
}

pub fn encode_action_decision(decision: &ActionDecision) -> String {
    match decision {
        ActionDecision::Highlighted { query, matches } => format!(
            "{{\"kind\":\"highlighted\",\"query\":{},\"matches\":{}}}",
            json_str(query),
            encode_controls(matches)
        ),
        ActionDecision::Listed { controls } => format!(
            "{{\"kind\":\"listed\",\"controls\":{}}}",
            encode_controls(controls)
        ),
        ActionDecision::PendingCreated {
            pending,
            replaced_request_id,
        } => format!(
            "{{\"kind\":\"pending_created\",\"pending\":{},\"replaced_request_id\":{}}}",
            encode_pending(pending),
            json_opt_u64(*replaced_request_id)
        ),
        ActionDecision::Cancelled {
            cancelled_request_id,
            reason,
        } => format!(
            "{{\"kind\":\"cancelled\",\"cancelled_request_id\":{},\"reason\":{}}}",
            json_opt_u64(*cancelled_request_id),
            json_str(reason)
        ),
        ActionDecision::ExecutePress {
            request_id,
            window_id,
            control_id,
            control_label,
            control_role,
        } => format!(
            "{{\"kind\":\"execute_press\",\"request_id\":{},\"window_id\":{},\"control_id\":{},\"control_label\":{},\"control_role\":{}}}",
            request_id,
            json_str(window_id),
            json_str(control_id),
            json_str(control_label),
            json_str(control_role)
        ),
        ActionDecision::Rejected {
            reason,
            message,
            candidates,
        } => format!(
            "{{\"kind\":\"rejected\",\"reason\":{},\"message\":{},\"candidates\":{}}}",
            json_str(reason.code()),
            json_str(message),
            encode_controls(candidates)
        ),
        ActionDecision::NoOp { message } => format!(
            "{{\"kind\":\"noop\",\"message\":{}}}",
            json_str(message)
        ),
    }
}

pub fn encode_engine_status(status: &EngineStatus) -> String {
    let target_json = status
        .target
        .as_ref()
        .map_or_else(|| "null".to_string(), encode_target);
    let pending_json = status
        .pending
        .as_ref()
        .map_or_else(|| "null".to_string(), encode_pending);
    let events: Vec<String> = status.recent_events.iter().map(encode_event).collect();
    format!(
        "{{\"running\":{},\"target\":{},\"snapshot_revision\":{},\"window_focused\":{},\"visible_control_count\":{},\"controls\":{},\"highlighted_control_ids\":{},\"pending\":{},\"pending_remaining_ms\":{},\"recent_events\":[{}]}}",
        status.running,
        target_json,
        status.snapshot_revision,
        status.window_focused,
        status.visible_control_count,
        encode_controls(&status.controls),
        encode_string_list(&status.highlighted_control_ids),
        pending_json,
        status.pending_remaining_ms,
        events.join(",")
    )
}

pub fn encode_voice_policy(policy: &VoicePolicyDecision) -> String {
    format!(
        "{{\"allowed\":{},\"reason\":{}}}",
        policy.allowed,
        json_str(&policy.reason)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_quotes_backslashes_and_control_chars() {
        let escaped = json_str("a\"b\\c\nd\t\u{0007}");
        assert_eq!(escaped, "\"a\\\"b\\\\c\\nd\\t\\u0007\"");
    }
}
