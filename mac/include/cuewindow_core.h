#ifndef CUEWINDOW_CORE_H
#define CUEWINDOW_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CueEngineHandle CueEngineHandle;

typedef struct CueControlInput {
    const char *control_id;
    const char *label;
    const char *role;
    bool enabled;
    bool visible;
} CueControlInput;

typedef struct CueSnapshotInput {
    const char *window_id;
    const char *window_title;
    const char *app_name;
    int32_t app_pid;
    bool window_focused;
    const char *frontmost_window_id;
    const CueControlInput *controls;
    size_t controls_len;
    uint64_t captured_at_ms;
} CueSnapshotInput;

CueEngineHandle *cue_engine_new(uint64_t confirmation_ttl_ms);
void cue_engine_free(CueEngineHandle *handle);
void cue_string_free(char *ptr);

char *cue_engine_start_session(
    CueEngineHandle *handle,
    const char *window_id,
    const char *window_title,
    const char *app_name,
    int32_t app_pid,
    bool is_demo,
    uint64_t now_ms
);

char *cue_engine_stop_session(
    CueEngineHandle *handle,
    uint64_t now_ms
);

char *cue_engine_ingest_snapshot(
    CueEngineHandle *handle,
    const CueSnapshotInput *snapshot
);

char *cue_engine_submit_command(
    CueEngineHandle *handle,
    const char *text,
    uint8_t source,
    uint64_t now_ms
);

char *cue_engine_ingest_partial_transcript(
    CueEngineHandle *handle,
    const char *partial_text,
    uint64_t now_ms
);

char *cue_engine_cancel(
    CueEngineHandle *handle,
    const char *reason,
    uint64_t now_ms
);

char *cue_engine_confirm_press(
    CueEngineHandle *handle,
    uint64_t request_id,
    const CueSnapshotInput *fresh_snapshot,
    uint64_t now_ms
);

char *cue_engine_status_json(
    const CueEngineHandle *handle,
    uint64_t now_ms
);

char *cue_engine_evaluate_voice_policy(
    bool recognizer_available,
    bool supports_on_device,
    bool speech_authorized,
    bool mic_authorized
);

#ifdef __cplusplus
}
#endif

#endif /* CUEWINDOW_CORE_H */
