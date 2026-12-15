//! C ABI boundary for linking CueWindow's portable Rust core into native hosts.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

use crate::engine::CueEngine;
use crate::json::{
    encode_action_decision, encode_engine_status, encode_snapshot_diff, encode_voice_policy,
};
use crate::model::{CommandSource, ControlItem, WindowSnapshot, WindowTarget};

/// Opaque handle owning a `CueEngine` instance across the C ABI.
pub struct CueEngineHandle {
    engine: CueEngine,
}

/// C-compatible input describing a single visible accessibility control.
#[repr(C)]
pub struct CueControlInput {
    pub control_id: *const c_char,
    pub label: *const c_char,
    pub role: *const c_char,
    pub enabled: bool,
    pub visible: bool,
}

/// C-compatible input describing a point-in-time window snapshot.
#[repr(C)]
pub struct CueSnapshotInput {
    pub window_id: *const c_char,
    pub window_title: *const c_char,
    pub app_name: *const c_char,
    pub app_pid: i32,
    pub window_focused: bool,
    pub frontmost_window_id: *const c_char,
    pub controls: *const CueControlInput,
    pub controls_len: usize,
    pub captured_at_ms: u64,
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    // SAFETY: Caller passes either null or a valid NUL-terminated C string for the call duration.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

fn into_c_string(s: String) -> *mut c_char {
    let cleaned = s.replace('\0', " ");
    match CString::new(cleaned) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new("{\"error\":\"encoding_failed\"}")
            .map(CString::into_raw)
            .unwrap_or(std::ptr::null_mut()),
    }
}

fn snapshot_from_ffi(input: *const CueSnapshotInput) -> Option<WindowSnapshot> {
    if input.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees `input` points to a valid `CueSnapshotInput` and `controls`
    // points to `controls_len` initialized `CueControlInput` elements (or is null when len == 0).
    let snap = unsafe { &*input };
    let mut controls = Vec::with_capacity(snap.controls_len);
    if !snap.controls.is_null() && snap.controls_len > 0 {
        let slice = unsafe { std::slice::from_raw_parts(snap.controls, snap.controls_len) };
        for item in slice {
            controls.push(ControlItem::sanitized(
                cstr_to_string(item.control_id),
                cstr_to_string(item.label),
                cstr_to_string(item.role),
                item.enabled,
                item.visible,
            ));
        }
    }
    Some(WindowSnapshot {
        window_id: cstr_to_string(snap.window_id),
        window_title: cstr_to_string(snap.window_title),
        app_name: cstr_to_string(snap.app_name),
        app_pid: snap.app_pid,
        window_focused: snap.window_focused,
        frontmost_window_id: cstr_to_string(snap.frontmost_window_id),
        controls,
        captured_at_ms: snap.captured_at_ms,
    })
}

/// Allocate a new engine handle. Free with `cue_engine_free`.
#[no_mangle]
pub extern "C" fn cue_engine_new(confirmation_ttl_ms: u64) -> *mut CueEngineHandle {
    match catch_unwind(|| {
        Box::into_raw(Box::new(CueEngineHandle {
            engine: CueEngine::new(confirmation_ttl_ms),
        }))
    }) {
        Ok(ptr) => ptr,
        Err(_) => std::ptr::null_mut(),
    }
}

/// Free an engine handle previously allocated by `cue_engine_new`.
///
/// # Safety
/// `handle` must be null or a valid pointer previously returned by `cue_engine_new`
/// and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_free(handle: *mut CueEngineHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` was created by `Box::into_raw` in `cue_engine_new`.
        unsafe {
            drop(Box::from_raw(handle));
        }
    }));
}

/// Free a UTF-8 JSON string returned by any `cue_*` function.
///
/// # Safety
/// `ptr` must be null or a valid pointer previously returned by a `cue_*` function
/// and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn cue_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `ptr` was created by `CString::into_raw` in `into_c_string`.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}

/// Start observing a single chosen window. Returns JSON-encoded `EngineStatus`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; string pointers must be null or valid C strings.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_start_session(
    handle: *mut CueEngineHandle,
    window_id: *const c_char,
    window_title: *const c_char,
    app_name: *const c_char,
    app_pid: i32,
    is_demo: bool,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let target = WindowTarget::sanitized(
            cstr_to_string(window_id),
            cstr_to_string(window_title),
            cstr_to_string(app_name),
            app_pid,
            is_demo,
        );
        encode_engine_status(&h.engine.start_session(target, now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Stop observing and cancel any pending press. Returns JSON-encoded `EngineStatus`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_stop_session(
    handle: *mut CueEngineHandle,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        encode_engine_status(&h.engine.stop_session(now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Ingest a refreshed window snapshot. Returns JSON-encoded `SnapshotDiff`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; `snapshot` must be null or valid.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_ingest_snapshot(
    handle: *mut CueEngineHandle,
    snapshot: *const CueSnapshotInput,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let Some(snap) = snapshot_from_ffi(snapshot) else {
            return "{\"changed\":false,\"revision\":0,\"added_count\":0,\"removed_count\":0,\"updated_count\":0,\"visible_count\":0,\"pending_invalidated\":false,\"invalidation_reason\":\"no_snapshot\",\"message\":\"Null snapshot\"}".to_string();
        };
        encode_snapshot_diff(&h.engine.ingest_snapshot(snap))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Submit a typed (`source = 0`) or finalized voice (`source = 1`) command.
/// Returns JSON-encoded `ActionDecision`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; `text` must be null or a valid C string.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_submit_command(
    handle: *mut CueEngineHandle,
    text: *const c_char,
    source: u8,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let cmd_source = match source {
            1 => CommandSource::VoiceFinal,
            2 => CommandSource::VoicePartial,
            _ => CommandSource::Typed,
        };
        let cmd = cstr_to_string(text);
        encode_action_decision(&h.engine.submit_command(&cmd, cmd_source, now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Feed a partial speech transcript for immediate spoken cancellation (`stop` / `cancel`).
/// Returns JSON-encoded `ActionDecision`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; `partial_text` must be null or a valid C string.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_ingest_partial_transcript(
    handle: *mut CueEngineHandle,
    partial_text: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let partial = cstr_to_string(partial_text);
        encode_action_decision(&h.engine.ingest_partial_transcript(&partial, now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Immediately cancel any pending action. Returns JSON-encoded `ActionDecision`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; `reason` must be null or a valid C string.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_cancel(
    handle: *mut CueEngineHandle,
    reason: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let why = cstr_to_string(reason);
        encode_action_decision(&h.engine.cancel(&why, now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Re-validate and consume a pending action upon separate physical confirmation.
/// Returns JSON-encoded `ActionDecision` (`execute_press` or `rejected`).
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer; `fresh_snapshot` must be null or valid.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_confirm_press(
    handle: *mut CueEngineHandle,
    request_id: u64,
    fresh_snapshot: *const CueSnapshotInput,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively borrowed for this call.
        let h = unsafe { &mut *handle };
        let Some(snap) = snapshot_from_ffi(fresh_snapshot) else {
            return "{\"kind\":\"rejected\",\"reason\":\"no_snapshot\",\"message\":\"Missing fresh snapshot at confirmation time.\",\"candidates\":[]}".to_string();
        };
        encode_action_decision(&h.engine.confirm_press(request_id, snap, now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Query current engine status. Returns JSON-encoded `EngineStatus`.
///
/// # Safety
/// `handle` must be a valid `CueEngineHandle` pointer.
#[no_mangle]
pub unsafe extern "C" fn cue_engine_status_json(
    handle: *const CueEngineHandle,
    now_ms: u64,
) -> *mut c_char {
    if handle.is_null() {
        return std::ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and shared-borrowed for this call.
        let h = unsafe { &*handle };
        encode_engine_status(&h.engine.status(now_ms))
    }));
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Evaluate the fail-closed on-device voice policy. Returns JSON-encoded `VoicePolicyDecision`.
#[no_mangle]
pub extern "C" fn cue_engine_evaluate_voice_policy(
    recognizer_available: bool,
    supports_on_device: bool,
    speech_authorized: bool,
    mic_authorized: bool,
) -> *mut c_char {
    let result = catch_unwind(|| {
        encode_voice_policy(&CueEngine::evaluate_voice_policy(
            recognizer_available,
            supports_on_device,
            speech_authorized,
            mic_authorized,
        ))
    });
    match result {
        Ok(json) => into_c_string(json),
        Err(_) => std::ptr::null_mut(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn take_json(ptr: *mut c_char) -> String {
        assert!(!ptr.is_null());
        // SAFETY: `ptr` came from `into_c_string` in this crate.
        let s = unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { cue_string_free(ptr) };
        s
    }

    #[test]
    fn ffi_round_trip_start_ingest_press_confirm_stop() {
        let handle = cue_engine_new(10_000);
        assert!(!handle.is_null());

        let win_id = CString::new("demo:1").unwrap();
        let win_title = CString::new("Demo Desk").unwrap();
        let app_name = CString::new("CueWindow Demo").unwrap();
        let status_json = take_json(unsafe {
            cue_engine_start_session(
                handle,
                win_id.as_ptr(),
                win_title.as_ptr(),
                app_name.as_ptr(),
                0,
                true,
                1_000,
            )
        });
        assert!(status_json.contains("\"running\":true"));

        let c_id = CString::new("btn-save").unwrap();
        let c_label = CString::new("Save Draft").unwrap();
        let c_role = CString::new("AXButton").unwrap();
        let controls = [CueControlInput {
            control_id: c_id.as_ptr(),
            label: c_label.as_ptr(),
            role: c_role.as_ptr(),
            enabled: true,
            visible: true,
        }];
        let snap = CueSnapshotInput {
            window_id: win_id.as_ptr(),
            window_title: win_title.as_ptr(),
            app_name: app_name.as_ptr(),
            app_pid: 0,
            window_focused: true,
            frontmost_window_id: win_id.as_ptr(),
            controls: controls.as_ptr(),
            controls_len: controls.len(),
            captured_at_ms: 1_050,
        };

        let diff_json = take_json(unsafe { cue_engine_ingest_snapshot(handle, &snap) });
        assert!(diff_json.contains("\"changed\":true"));
        assert!(diff_json.contains("\"revision\":1"));

        let cmd = CString::new("press Save Draft").unwrap();
        let staged_json =
            take_json(unsafe { cue_engine_submit_command(handle, cmd.as_ptr(), 0, 1_100) });
        assert!(staged_json.contains("\"kind\":\"pending_created\""));
        assert!(staged_json.contains("\"request_id\":1"));

        let exec_json = take_json(unsafe { cue_engine_confirm_press(handle, 1, &snap, 1_200) });
        assert!(exec_json.contains("\"kind\":\"execute_press\""));
        assert!(exec_json.contains("\"control_id\":\"btn-save\""));

        let dup_json = take_json(unsafe { cue_engine_confirm_press(handle, 1, &snap, 1_250) });
        assert!(dup_json.contains("\"reason\":\"duplicate_or_consumed\""));

        let stopped_json = take_json(unsafe { cue_engine_stop_session(handle, 1_300) });
        assert!(stopped_json.contains("\"running\":false"));

        let policy_json = take_json(cue_engine_evaluate_voice_policy(true, false, true, true));
        assert!(policy_json.contains("\"allowed\":false"));

        unsafe { cue_engine_free(handle) };
    }
}
