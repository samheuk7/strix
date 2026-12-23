// Thin C shim around libmpv, loaded at runtime with dlopen.
// The app builds and runs without libmpv; playback falls back to AVPlayer.
#pragma once
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int event_id;
    int error;
    const char *prop_name;   // valid until next wait_event
    int prop_format;         // 0 none, 1 string, 3 flag, 4 int64, 5 double
    double dval;
    int64_t ival;
    int flag;
    const char *sval;
} strix_mpv_event;

enum {
    STRIX_MPV_EVENT_NONE = 0,
    STRIX_MPV_EVENT_SHUTDOWN = 1,
    STRIX_MPV_EVENT_END_FILE = 7,
    STRIX_MPV_EVENT_FILE_LOADED = 8,
    STRIX_MPV_EVENT_PROPERTY_CHANGE = 22,
};

enum {
    STRIX_MPV_FORMAT_NONE = 0,
    STRIX_MPV_FORMAT_STRING = 1,
    STRIX_MPV_FORMAT_FLAG = 3,
    STRIX_MPV_FORMAT_INT64 = 4,
    STRIX_MPV_FORMAT_DOUBLE = 5,
};

/// Tries to dlopen libmpv. `extra_path` may be NULL. Returns true when usable.
bool strix_mpv_load(const char *extra_path);
/// Path of the loaded library, or NULL.
const char *strix_mpv_loaded_path(void);

void *strix_mpv_create(void);
int strix_mpv_set_option(void *h, const char *name, const char *value);
int strix_mpv_initialize(void *h);
int strix_mpv_command(void *h, const char **args);
int strix_mpv_set_property_string(void *h, const char *name, const char *value);
/// Returns a malloc'd copy (free with free()), or NULL.
char *strix_mpv_get_string(void *h, const char *name);
int strix_mpv_get_double(void *h, const char *name, double *out);
int strix_mpv_get_int(void *h, const char *name, int64_t *out);
int strix_mpv_observe(void *h, uint64_t id, const char *name, int format);
int strix_mpv_wait_event(void *h, double timeout, strix_mpv_event *out);
void strix_mpv_set_wakeup(void *h, void (*cb)(void *), void *ctx);
void strix_mpv_wakeup(void *h);
void strix_mpv_destroy(void *h);

/// OpenGL render context. Must be called with the target GL context current.
void *strix_mpv_render_create_gl(void *h);
void strix_mpv_render_set_update(void *rc, void (*cb)(void *), void *ctx);
uint64_t strix_mpv_render_update(void *rc);
/// Renders into the currently bound framebuffer of the current GL context.
int strix_mpv_render_gl(void *rc, int width, int height);
void strix_mpv_render_report_swap(void *rc);
void strix_mpv_render_free(void *rc);

#ifdef __cplusplus
}
#endif
