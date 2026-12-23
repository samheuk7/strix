#define GL_SILENCE_DEPRECATION 1
#include "mpv_shim.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <OpenGL/gl3.h>

// ---- Minimal mirror of the stable libmpv client/render ABI (API 2.x) ----
typedef struct { int event_id; int error; uint64_t reply_userdata; void *data; } mpv_event_t;
typedef struct { const char *name; int format; void *data; } mpv_event_property_t;
typedef struct { int type; void *data; } mpv_render_param_t;
typedef struct { void *(*get_proc_address)(void *ctx, const char *name); void *get_proc_address_ctx; } mpv_opengl_init_params_t;
typedef struct { int fbo; int w; int h; int internal_format; } mpv_opengl_fbo_t;

enum {
    P_INVALID = 0, P_API_TYPE = 1, P_GL_INIT = 2, P_GL_FBO = 3, P_FLIP_Y = 4,
    P_ADVANCED_CONTROL = 10, P_BLOCK_FOR_TARGET_TIME = 12,
};

static void *lib = NULL;
static char loaded_path[1024];

static void *(*f_create)(void);
static int (*f_initialize)(void *);
static int (*f_set_option_string)(void *, const char *, const char *);
static int (*f_command)(void *, const char **);
static int (*f_set_property_string)(void *, const char *, const char *);
static char *(*f_get_property_string)(void *, const char *);
static int (*f_get_property)(void *, const char *, int, void *);
static int (*f_observe_property)(void *, uint64_t, const char *, int);
static mpv_event_t *(*f_wait_event)(void *, double);
static void (*f_set_wakeup_callback)(void *, void (*)(void *), void *);
static void (*f_wakeup)(void *);
static void (*f_terminate_destroy)(void *);
static void (*f_free)(void *);
static int (*f_render_context_create)(void **, void *, mpv_render_param_t *);
static void (*f_render_context_set_update_callback)(void *, void (*)(void *), void *);
static uint64_t (*f_render_context_update)(void *);
static int (*f_render_context_render)(void *, mpv_render_param_t *);
static void (*f_render_context_report_swap)(void *);
static void (*f_render_context_free)(void *);

#define LOAD(sym, name) do { *(void **)(&sym) = dlsym(lib, name); if (!sym) goto fail; } while (0)

bool strix_mpv_load(const char *extra_path) {
    if (lib) return true;
    const char *home = getenv("HOME");
    char bundled_v2[1024] = {0};
    char bundled_plain[1024] = {0};
    char exec_buf[1024] = {0};
    uint32_t exec_sz = (uint32_t)sizeof(exec_buf);
    if (_NSGetExecutablePath(exec_buf, &exec_sz) == 0) {
        char *slash = strrchr(exec_buf, '/');
        if (slash) {
            *slash = '\0';
            snprintf(bundled_v2, sizeof(bundled_v2), "%s/../Frameworks/libmpv.2.dylib", exec_buf);
            snprintf(bundled_plain, sizeof(bundled_plain), "%s/../Frameworks/libmpv.dylib", exec_buf);
        }
    }
    char home_lib_v2[1024] = {0};
    char home_lib_plain[1024] = {0};
    if (home && *home) {
        snprintf(home_lib_v2, sizeof(home_lib_v2), "%s/lib/libmpv.2.dylib", home);
        snprintf(home_lib_plain, sizeof(home_lib_plain), "%s/lib/libmpv.dylib", home);
    }

    const char *candidates[] = {
        extra_path,
        getenv("STRIX_LIBMPV"),
        bundled_v2,
        bundled_plain,
        "/Applications/Strix.app/Contents/Frameworks/libmpv.2.dylib",
        "/Applications/Strix.app/Contents/Frameworks/libmpv.dylib",
        home_lib_v2,
        home_lib_plain,
        "/opt/homebrew/lib/libmpv.2.dylib",
        "/usr/local/lib/libmpv.2.dylib",
        "/opt/homebrew/lib/libmpv.dylib",
        "/usr/local/lib/libmpv.dylib",
        "/Applications/IINA.app/Contents/Frameworks/libmpv.2.dylib",
        "/Applications/IINA.app/Contents/Frameworks/libmpv.dylib",
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        const char *p = candidates[i];
        if (!p || !*p) continue;
        if (access(p, R_OK) != 0) continue;
        lib = dlopen(p, RTLD_NOW | RTLD_LOCAL);
        if (!lib) continue;
        LOAD(f_create, "mpv_create");
        LOAD(f_initialize, "mpv_initialize");
        LOAD(f_set_option_string, "mpv_set_option_string");
        LOAD(f_command, "mpv_command");
        LOAD(f_set_property_string, "mpv_set_property_string");
        LOAD(f_get_property_string, "mpv_get_property_string");
        LOAD(f_get_property, "mpv_get_property");
        LOAD(f_observe_property, "mpv_observe_property");
        LOAD(f_wait_event, "mpv_wait_event");
        LOAD(f_set_wakeup_callback, "mpv_set_wakeup_callback");
        LOAD(f_wakeup, "mpv_wakeup");
        LOAD(f_terminate_destroy, "mpv_terminate_destroy");
        LOAD(f_free, "mpv_free");
        LOAD(f_render_context_create, "mpv_render_context_create");
        LOAD(f_render_context_set_update_callback, "mpv_render_context_set_update_callback");
        LOAD(f_render_context_update, "mpv_render_context_update");
        LOAD(f_render_context_render, "mpv_render_context_render");
        LOAD(f_render_context_report_swap, "mpv_render_context_report_swap");
        LOAD(f_render_context_free, "mpv_render_context_free");
        strncpy(loaded_path, p, sizeof(loaded_path) - 1);
        return true;
    fail:
        dlclose(lib);
        lib = NULL;
    }
    return false;
}

const char *strix_mpv_loaded_path(void) { return lib ? loaded_path : NULL; }

void *strix_mpv_create(void) { return lib ? f_create() : NULL; }
int strix_mpv_set_option(void *h, const char *n, const char *v) { return f_set_option_string(h, n, v); }
int strix_mpv_initialize(void *h) { return f_initialize(h); }
int strix_mpv_command(void *h, const char **args) { return f_command(h, args); }
int strix_mpv_set_property_string(void *h, const char *n, const char *v) { return f_set_property_string(h, n, v); }

char *strix_mpv_get_string(void *h, const char *name) {
    char *s = f_get_property_string(h, name);
    if (!s) return NULL;
    char *copy = strdup(s);
    f_free(s);
    return copy;
}

int strix_mpv_get_double(void *h, const char *name, double *out) { return f_get_property(h, name, STRIX_MPV_FORMAT_DOUBLE, out); }
int strix_mpv_get_int(void *h, const char *name, int64_t *out) { return f_get_property(h, name, STRIX_MPV_FORMAT_INT64, out); }
int strix_mpv_observe(void *h, uint64_t id, const char *name, int format) { return f_observe_property(h, id, name, format); }

int strix_mpv_wait_event(void *h, double timeout, strix_mpv_event *out) {
    memset(out, 0, sizeof(*out));
    mpv_event_t *ev = f_wait_event(h, timeout);
    if (!ev) return 0;
    out->event_id = ev->event_id;
    out->error = ev->error;
    if (ev->event_id == STRIX_MPV_EVENT_PROPERTY_CHANGE && ev->data) {
        mpv_event_property_t *p = (mpv_event_property_t *)ev->data;
        out->prop_name = p->name;
        out->prop_format = p->format;
        if (p->data) {
            switch (p->format) {
                case STRIX_MPV_FORMAT_DOUBLE: out->dval = *(double *)p->data; break;
                case STRIX_MPV_FORMAT_INT64: out->ival = *(int64_t *)p->data; break;
                case STRIX_MPV_FORMAT_FLAG: out->flag = *(int *)p->data; break;
                case STRIX_MPV_FORMAT_STRING: out->sval = *(char **)p->data; break;
                default: break;
            }
        }
    }
    return out->event_id;
}

void strix_mpv_set_wakeup(void *h, void (*cb)(void *), void *ctx) { f_set_wakeup_callback(h, cb, ctx); }
void strix_mpv_wakeup(void *h) { f_wakeup(h); }
void strix_mpv_destroy(void *h) { if (h) f_terminate_destroy(h); }

// ---- OpenGL rendering ----
static void *gl_proc(void *ctx, const char *name) {
    (void)ctx;
    static void *gl = NULL;
    if (!gl) gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL);
    return gl ? dlsym(gl, name) : NULL;
}

void *strix_mpv_render_create_gl(void *h) {
    void *rc = NULL;
    mpv_opengl_init_params_t init = { gl_proc, NULL };
    int no = 0;
    mpv_render_param_t params[] = {
        { P_API_TYPE, (void *)"opengl" },
        { P_GL_INIT, &init },
        { P_ADVANCED_CONTROL, &no },
        { P_INVALID, NULL },
    };
    if (f_render_context_create(&rc, h, params) < 0) return NULL;
    return rc;
}

void strix_mpv_render_set_update(void *rc, void (*cb)(void *), void *ctx) { f_render_context_set_update_callback(rc, cb, ctx); }
uint64_t strix_mpv_render_update(void *rc) { return f_render_context_update(rc); }

int strix_mpv_render_gl(void *rc, int width, int height) {
    GLint fbo = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
    mpv_opengl_fbo_t target = { (int)fbo, width, height, 0 };
    int flip = 1;
    int block = 0;
    mpv_render_param_t params[] = {
        { P_GL_FBO, &target },
        { P_FLIP_Y, &flip },
        { P_BLOCK_FOR_TARGET_TIME, &block },
        { P_INVALID, NULL },
    };
    return f_render_context_render(rc, params);
}

void strix_mpv_render_report_swap(void *rc) { f_render_context_report_swap(rc); }
void strix_mpv_render_free(void *rc) { if (rc) f_render_context_free(rc); }
