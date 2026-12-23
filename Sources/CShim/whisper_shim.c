#include "whisper_shim.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>

// ---- Minimal ABI mirror of whisper.cpp >= 1.9.x (verified against whisper.h 1.9.6-dev) ----

typedef int32_t whisper_token;

typedef struct {
    int n_text_layer;
    int n_head;
} w_ahead;

typedef struct {
    size_t n_heads;
    const w_ahead *heads;
} w_aheads;

typedef struct {
    bool  use_gpu;
    bool  flash_attn;
    int   gpu_device;
    bool  dtw_token_timestamps;
    int   dtw_aheads_preset;
    int   dtw_n_top;
    w_aheads dtw_aheads;
    size_t dtw_mem_size;
} w_context_params;

typedef struct {
    float threshold;
    int   min_speech_duration_ms;
    int   min_silence_duration_ms;
    float max_speech_duration_s;
    int   speech_pad_ms;
    float samples_overlap;
} w_vad_params;

typedef struct {
    int  n_threads;
    bool use_gpu;
    int  gpu_device;
} w_vad_context_params;

typedef void (*w_new_segment_cb)(void *ctx, void *state, int n_new, void *user_data);
typedef void (*w_progress_cb)(void *ctx, void *state, int progress, void *user_data);
typedef bool (*w_encoder_begin_cb)(void *ctx, void *state, void *user_data);
typedef bool (*w_abort_cb)(void *user_data);
typedef void (*w_logits_filter_cb)(void *ctx, void *state, const void *tokens, int n_tokens, float *logits, void *user_data);
typedef void (*w_log_cb)(int level, const char *text, void *user_data);

typedef struct {
    int strategy;
    int n_threads;
    int n_max_text_ctx;
    int offset_ms;
    int duration_ms;

    bool translate;
    bool no_context;
    bool no_timestamps;
    bool single_segment;
    bool print_special;
    bool print_progress;
    bool print_realtime;
    bool print_timestamps;

    bool  token_timestamps;
    float thold_pt;
    float thold_ptsum;
    int   max_len;
    bool  split_on_word;
    int   max_tokens;

    bool debug_mode;
    int  audio_ctx;
    bool tdrz_enable;

    const char *suppress_regex;
    const char *initial_prompt;
    bool carry_initial_prompt;
    const whisper_token *prompt_tokens;
    int prompt_n_tokens;

    const char *language;
    bool detect_language;

    bool suppress_blank;
    bool suppress_nst;

    float temperature;
    float max_initial_ts;
    float length_penalty;

    float temperature_inc;
    float entropy_thold;
    float logprob_thold;
    float no_speech_thold;

    struct { int best_of; } greedy;
    struct { int beam_size; float patience; } beam_search;

    w_new_segment_cb new_segment_callback;
    void *new_segment_callback_user_data;
    w_progress_cb progress_callback;
    void *progress_callback_user_data;
    w_encoder_begin_cb encoder_begin_callback;
    void *encoder_begin_callback_user_data;
    w_abort_cb abort_callback;
    void *abort_callback_user_data;
    w_logits_filter_cb logits_filter_callback;
    void *logits_filter_callback_user_data;

    const void **grammar_rules;
    size_t n_grammar_rules;
    size_t i_start_rule;
    float grammar_penalty;

    bool vad;
    const char *vad_model_path;
    w_vad_params vad_params;
} w_full_params;

// ---- Dynamic library state ----

static void *wlib = NULL;
static char w_loaded_path[1024];

static const char *(*f_version)(void);
static w_context_params (*f_context_default_params)(void);
static w_full_params (*f_full_default_params)(int strategy);
static void *(*f_init_from_file_with_params)(const char *path, w_context_params params);
static void (*f_free)(void *ctx);
static int (*f_pcm_to_mel)(void *ctx, const float *samples, int n_samples, int n_threads);
static int (*f_lang_max_id)(void);
static const char *(*f_lang_str)(int id);
static int (*f_lang_auto_detect)(void *ctx, int offset_ms, int n_threads, float *lang_probs);
static int (*f_full)(void *ctx, w_full_params params, const float *samples, int n_samples);
static int (*f_full_n_segments)(void *ctx);
static int (*f_full_lang_id)(void *ctx);
static int64_t (*f_full_get_segment_t0)(void *ctx, int i_seg);
static int64_t (*f_full_get_segment_t1)(void *ctx, int i_seg);
static const char *(*f_full_get_segment_text)(void *ctx, int i_seg);
static float (*f_full_get_segment_no_speech_prob)(void *ctx, int i_seg);
static int (*f_full_n_tokens)(void *ctx, int i_seg);
static const char *(*f_full_get_token_text)(void *ctx, int i_seg, int i_tok);
static whisper_token (*f_full_get_token_id)(void *ctx, int i_seg, int i_tok);
static float (*f_full_get_token_p)(void *ctx, int i_seg, int i_tok);
static int64_t (*f_full_get_token_t0)(void *ctx, int i_seg, int i_tok);
static int64_t (*f_full_get_token_t1)(void *ctx, int i_seg, int i_tok);
static whisper_token (*f_token_eot)(void *ctx);
static void (*f_log_set)(w_log_cb cb, void *user_data);

// Silero VAD symbols (v1.9.x)
static w_vad_params (*f_vad_default_params)(void);
static w_vad_context_params (*f_vad_default_context_params)(void);
static void *(*f_vad_init_from_file_with_params)(const char *path, w_vad_context_params params);
static void *(*f_vad_segments_from_samples)(void *vctx, w_vad_params params, const float *samples, int n_samples);
static int (*f_vad_segments_n_segments)(void *segs);
static float (*f_vad_segments_get_segment_t0)(void *segs, int i);
static float (*f_vad_segments_get_segment_t1)(void *segs, int i);
static void (*f_vad_free_segments)(void *segs);
static void (*f_vad_free)(void *vctx);

static pthread_mutex_t w_err_lock = PTHREAD_MUTEX_INITIALIZER;
static char w_last_error[1024] = {0};

static void capture_log(int level, const char *text, void *user_data) {
    (void)user_data;
    // GGML_LOG_LEVEL_ERROR = 4, GGML_LOG_LEVEL_WARN = 3
    if (level >= 4 && text && *text) {
        pthread_mutex_lock(&w_err_lock);
        size_t len = strlen(text);
        if (len >= sizeof(w_last_error)) len = sizeof(w_last_error) - 1;
        memcpy(w_last_error, text, len);
        w_last_error[len] = '\0';
        while (len > 0 && (w_last_error[len - 1] == '\n' || w_last_error[len - 1] == '\r')) {
            w_last_error[--len] = '\0';
        }
        pthread_mutex_unlock(&w_err_lock);
    }
}

const char *strix_whisper_last_error(void) {
    return w_last_error;
}

void strix_whisper_clear_last_error(void) {
    pthread_mutex_lock(&w_err_lock);
    w_last_error[0] = '\0';
    pthread_mutex_unlock(&w_err_lock);
}

#define WLOAD(sym, name) do { *(void **)(&sym) = dlsym(wlib, name); if (!sym) goto fail; } while (0)

bool strix_whisper_load(const char *extra_path) {
    if (wlib) return true;
    const char *home = getenv("HOME");
    char bundled_lib[1024] = {0};
    char exec_buf[1024] = {0};
    uint32_t exec_sz = (uint32_t)sizeof(exec_buf);
    if (_NSGetExecutablePath(exec_buf, &exec_sz) == 0) {
        char *slash = strrchr(exec_buf, '/');
        if (slash) {
            *slash = '\0';
            snprintf(bundled_lib, sizeof(bundled_lib), "%s/../Frameworks/libwhisper.dylib", exec_buf);
        }
    }
    char home_lib1[1024] = {0};
    char home_lib2[1024] = {0};
    char home_lib3[1024] = {0};
    if (home && *home) {
        snprintf(home_lib1, sizeof(home_lib1), "%s/lib/libwhisper.dylib", home);
        snprintf(home_lib2, sizeof(home_lib2), "%s/bin/libwhisper.dylib", home);
        snprintf(home_lib3, sizeof(home_lib3), "%s/Downloads/whisper.cpp/build/src/libwhisper.dylib", home);
    }

    const char *candidates[] = {
        extra_path,
        getenv("STRIX_LIBWHISPER"),
        bundled_lib,
        "/Applications/Strix.app/Contents/Frameworks/libwhisper.dylib",
        home_lib1,
        home_lib2,
        "/opt/homebrew/lib/libwhisper.dylib",
        "/usr/local/lib/libwhisper.dylib",
        home_lib3,
    };

    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        const char *p = candidates[i];
        if (!p || !*p) continue;
        if (access(p, R_OK) != 0) continue;
        wlib = dlopen(p, RTLD_NOW | RTLD_LOCAL);
        if (!wlib) continue;

        // Require whisper.cpp >= 1.9.x ABI symbols (including VAD & token_t0) to prevent struct layout mismatch.
        WLOAD(f_version, "whisper_version");
        WLOAD(f_context_default_params, "whisper_context_default_params");
        WLOAD(f_full_default_params, "whisper_full_default_params");
        WLOAD(f_init_from_file_with_params, "whisper_init_from_file_with_params");
        WLOAD(f_free, "whisper_free");
        WLOAD(f_pcm_to_mel, "whisper_pcm_to_mel");
        WLOAD(f_lang_max_id, "whisper_lang_max_id");
        WLOAD(f_lang_str, "whisper_lang_str");
        WLOAD(f_lang_auto_detect, "whisper_lang_auto_detect");
        WLOAD(f_full, "whisper_full");
        WLOAD(f_full_n_segments, "whisper_full_n_segments");
        WLOAD(f_full_lang_id, "whisper_full_lang_id");
        WLOAD(f_full_get_segment_t0, "whisper_full_get_segment_t0");
        WLOAD(f_full_get_segment_t1, "whisper_full_get_segment_t1");
        WLOAD(f_full_get_segment_text, "whisper_full_get_segment_text");
        WLOAD(f_full_get_segment_no_speech_prob, "whisper_full_get_segment_no_speech_prob");
        WLOAD(f_full_n_tokens, "whisper_full_n_tokens");
        WLOAD(f_full_get_token_text, "whisper_full_get_token_text");
        WLOAD(f_full_get_token_id, "whisper_full_get_token_id");
        WLOAD(f_full_get_token_p, "whisper_full_get_token_p");
        WLOAD(f_full_get_token_t0, "whisper_full_get_token_t0");
        WLOAD(f_full_get_token_t1, "whisper_full_get_token_t1");
        WLOAD(f_token_eot, "whisper_token_eot");
        WLOAD(f_vad_default_params, "whisper_vad_default_params");
        WLOAD(f_vad_default_context_params, "whisper_vad_default_context_params");
        WLOAD(f_vad_init_from_file_with_params, "whisper_vad_init_from_file_with_params");
        WLOAD(f_vad_segments_from_samples, "whisper_vad_segments_from_samples");
        WLOAD(f_vad_segments_n_segments, "whisper_vad_segments_n_segments");
        WLOAD(f_vad_segments_get_segment_t0, "whisper_vad_segments_get_segment_t0");
        WLOAD(f_vad_segments_get_segment_t1, "whisper_vad_segments_get_segment_t1");
        WLOAD(f_vad_free_segments, "whisper_vad_free_segments");
        WLOAD(f_vad_free, "whisper_vad_free");
        *(void **)(&f_log_set) = dlsym(wlib, "whisper_log_set");
        if (f_log_set) f_log_set(capture_log, NULL);

        strncpy(w_loaded_path, p, sizeof(w_loaded_path) - 1);
        w_loaded_path[sizeof(w_loaded_path) - 1] = '\0';
        return true;

    fail:
        dlclose(wlib);
        wlib = NULL;
    }
    return false;
}

const char *strix_whisper_loaded_path(void) { return wlib ? w_loaded_path : NULL; }
const char *strix_whisper_version(void) { return (wlib && f_version) ? f_version() : NULL; }

void *strix_whisper_init(const char *model_path, bool use_gpu, bool flash_attn, int gpu_device) {
    if (!wlib || !model_path) return NULL;
    w_context_params cp = f_context_default_params();
    cp.use_gpu = use_gpu;
    cp.flash_attn = flash_attn;
    cp.gpu_device = gpu_device;
    return f_init_from_file_with_params(model_path, cp);
}

void strix_whisper_free(void *ctx) {
    if (wlib && ctx) f_free(ctx);
}

int strix_whisper_lang_max_id(void) { return wlib ? f_lang_max_id() : -1; }
const char *strix_whisper_lang_str(int id) { return wlib ? f_lang_str(id) : NULL; }

int strix_whisper_detect_language(
    void *ctx,
    const float *samples,
    int n_samples,
    int n_threads,
    float *out_probs,
    int max_langs) {
    if (!wlib || !ctx || !samples || n_samples <= 0) return -1;
    if (f_pcm_to_mel(ctx, samples, n_samples, n_threads > 0 ? n_threads : 4) != 0) return -2;
    int needed = f_lang_max_id() + 1;
    if (needed <= 0) return -3;
    float *buf = (float *)calloc((size_t)needed, sizeof(float));
    if (!buf) return -4;
    int top = f_lang_auto_detect(ctx, 0, n_threads > 0 ? n_threads : 4, buf);
    if (out_probs && max_langs > 0) {
        int copy = needed < max_langs ? needed : max_langs;
        memcpy(out_probs, buf, (size_t)copy * sizeof(float));
    }
    free(buf);
    return top;
}

typedef struct {
    strix_whisper_segment_cb seg_cb;
    strix_whisper_progress_cb prog_cb;
    strix_whisper_abort_cb abort_cb;
    void *user_data;
} callback_bridge;

static void bridge_new_segment(void *ctx, void *state, int n_new, void *ud) {
    (void)state;
    callback_bridge *b = (callback_bridge *)ud;
    if (!b || !b->seg_cb) return;
    int total = f_full_n_segments(ctx);
    int first = total - n_new;
    if (first < 0) first = 0;
    for (int i = first; i < total; i++) {
        b->seg_cb(i, b->user_data);
    }
}

static void bridge_progress(void *ctx, void *state, int progress, void *ud) {
    (void)ctx; (void)state;
    callback_bridge *b = (callback_bridge *)ud;
    if (b && b->prog_cb) b->prog_cb(progress, b->user_data);
}

static bool bridge_abort(void *ud) {
    callback_bridge *b = (callback_bridge *)ud;
    return (b && b->abort_cb) ? b->abort_cb(b->user_data) : false;
}

static bool bridge_encoder_begin(void *ctx, void *state, void *ud) {
    (void)ctx; (void)state;
    callback_bridge *b = (callback_bridge *)ud;
    return !(b && b->abort_cb && b->abort_cb(b->user_data));
}

int strix_whisper_transcribe(
    void *ctx,
    const float *samples,
    int n_samples,
    const strix_whisper_run_config *cfg,
    strix_whisper_segment_cb seg_cb,
    strix_whisper_progress_cb prog_cb,
    strix_whisper_abort_cb abort_cb,
    void *user_data) {
    if (!wlib || !ctx || !samples || n_samples <= 0 || !cfg) return -1;

    int strategy = cfg->beam_size > 1 ? 1 : 0; // 0 = GREEDY, 1 = BEAM_SEARCH
    w_full_params wp = f_full_default_params(strategy);
    wp.n_threads = cfg->n_threads > 0 ? cfg->n_threads : 4;
    wp.n_max_text_ctx = cfg->max_context;
    wp.no_context = cfg->no_context;
    if (cfg->audio_ctx > 0) wp.audio_ctx = cfg->audio_ctx;
    wp.print_special = false;
    wp.print_progress = false;
    wp.print_realtime = false;
    wp.print_timestamps = false;
    wp.token_timestamps = cfg->token_timestamps;
    wp.max_len = cfg->max_len;
    wp.split_on_word = cfg->split_on_word;
    wp.suppress_blank = true;
    wp.suppress_nst = cfg->suppress_nst;
    wp.temperature = 0.0f;
    wp.temperature_inc = 0.2f;
    wp.carry_initial_prompt = cfg->carry_initial_prompt;
    wp.no_speech_thold = cfg->no_speech_thold;
    wp.entropy_thold = cfg->entropy_thold;
    wp.logprob_thold = cfg->logprob_thold;

    if (strategy == 1) {
        wp.beam_search.beam_size = cfg->beam_size;
    } else {
        wp.greedy.best_of = 1;
    }

    if (cfg->language && cfg->language[0] != '\0' && strcmp(cfg->language, "auto") != 0) {
        wp.language = cfg->language;
    } else {
        wp.language = "auto";
    }
    if (cfg->initial_prompt && cfg->initial_prompt[0] != '\0') {
        wp.initial_prompt = cfg->initial_prompt;
    }

    if (cfg->vad_model_path && cfg->vad_model_path[0] != '\0') {
        wp.vad = true;
        wp.vad_model_path = cfg->vad_model_path;
        wp.vad_params = f_vad_default_params();
        if (cfg->vad_threshold > 0) wp.vad_params.threshold = cfg->vad_threshold;
        if (cfg->vad_min_speech_ms > 0) wp.vad_params.min_speech_duration_ms = cfg->vad_min_speech_ms;
        if (cfg->vad_min_silence_ms > 0) wp.vad_params.min_silence_duration_ms = cfg->vad_min_silence_ms;
        if (cfg->vad_max_speech_s > 0) wp.vad_params.max_speech_duration_s = cfg->vad_max_speech_s;
        if (cfg->vad_speech_pad_ms >= 0) wp.vad_params.speech_pad_ms = cfg->vad_speech_pad_ms;
    }

    callback_bridge bridge = { seg_cb, prog_cb, abort_cb, user_data };
    if (seg_cb) {
        wp.new_segment_callback = bridge_new_segment;
        wp.new_segment_callback_user_data = &bridge;
    }
    if (prog_cb) {
        wp.progress_callback = bridge_progress;
        wp.progress_callback_user_data = &bridge;
    }
    if (abort_cb) {
        wp.abort_callback = bridge_abort;
        wp.abort_callback_user_data = &bridge;
        wp.encoder_begin_callback = bridge_encoder_begin;
        wp.encoder_begin_callback_user_data = &bridge;
    }

    return f_full(ctx, wp, samples, n_samples);
}

int strix_whisper_n_segments(void *ctx) { return (wlib && ctx) ? f_full_n_segments(ctx) : 0; }
int strix_whisper_lang_id(void *ctx) { return (wlib && ctx) ? f_full_lang_id(ctx) : -1; }
int64_t strix_whisper_segment_t0(void *ctx, int i_seg) { return (wlib && ctx) ? f_full_get_segment_t0(ctx, i_seg) : 0; }
int64_t strix_whisper_segment_t1(void *ctx, int i_seg) { return (wlib && ctx) ? f_full_get_segment_t1(ctx, i_seg) : 0; }
const char *strix_whisper_segment_text(void *ctx, int i_seg) { return (wlib && ctx) ? f_full_get_segment_text(ctx, i_seg) : ""; }
float strix_whisper_segment_no_speech_prob(void *ctx, int i_seg) { return (wlib && ctx) ? f_full_get_segment_no_speech_prob(ctx, i_seg) : 0.0f; }
int strix_whisper_segment_n_tokens(void *ctx, int i_seg) { return (wlib && ctx) ? f_full_n_tokens(ctx, i_seg) : 0; }

const char *strix_whisper_token_text(void *ctx, int i_seg, int i_tok) { return (wlib && ctx) ? f_full_get_token_text(ctx, i_seg, i_tok) : ""; }
float strix_whisper_token_p(void *ctx, int i_seg, int i_tok) { return (wlib && ctx) ? f_full_get_token_p(ctx, i_seg, i_tok) : 0.0f; }
int64_t strix_whisper_token_t0(void *ctx, int i_seg, int i_tok) { return (wlib && ctx) ? f_full_get_token_t0(ctx, i_seg, i_tok) : 0; }
int64_t strix_whisper_token_t1(void *ctx, int i_seg, int i_tok) { return (wlib && ctx) ? f_full_get_token_t1(ctx, i_seg, i_tok) : 0; }
bool strix_whisper_token_is_special(void *ctx, int i_seg, int i_tok) {
    if (!wlib || !ctx) return false;
    return f_full_get_token_id(ctx, i_seg, i_tok) >= f_token_eot(ctx);
}

void *strix_whisper_vad_open(const char *vad_model_path, int n_threads) {
    if (!wlib || !vad_model_path || !*vad_model_path) return NULL;
    w_vad_context_params cp = f_vad_default_context_params();
    cp.n_threads = n_threads > 0 ? n_threads : 4;
    cp.use_gpu = false;
    return f_vad_init_from_file_with_params(vad_model_path, cp);
}

void strix_whisper_vad_close(void *vctx) {
    if (wlib && vctx) f_vad_free(vctx);
}

int strix_whisper_vad_detect_with_ctx(
    void *vctx,
    const float *samples,
    int n_samples,
    float threshold,
    int min_speech_ms,
    int min_silence_ms,
    float max_speech_s,
    int speech_pad_ms,
    float *out_starts,
    float *out_ends,
    int max_segments) {
    if (!wlib || !vctx || !samples || n_samples <= 0 || !out_starts || !out_ends || max_segments <= 0) return -1;

    w_vad_params vp = f_vad_default_params();
    if (threshold > 0) vp.threshold = threshold;
    if (min_speech_ms > 0) vp.min_speech_duration_ms = min_speech_ms;
    if (min_silence_ms > 0) vp.min_silence_duration_ms = min_silence_ms;
    if (max_speech_s > 0) vp.max_speech_duration_s = max_speech_s;
    if (speech_pad_ms >= 0) vp.speech_pad_ms = speech_pad_ms;

    void *segs = f_vad_segments_from_samples(vctx, vp, samples, n_samples);
    if (!segs) return -3;

    int n = f_vad_segments_n_segments(segs);
    int out = n < max_segments ? n : max_segments;
    for (int i = 0; i < out; i++) {
        // whisper_vad_segments_get_segment_t0/t1 return centiseconds (same unit as whisper segment t0/t1)
        out_starts[i] = f_vad_segments_get_segment_t0(segs, i) / 100.0f;
        out_ends[i] = f_vad_segments_get_segment_t1(segs, i) / 100.0f;
    }
    f_vad_free_segments(segs);
    return out;
}

int strix_whisper_vad_detect(
    const char *vad_model_path,
    const float *samples,
    int n_samples,
    int n_threads,
    float threshold,
    int min_speech_ms,
    int min_silence_ms,
    float max_speech_s,
    int speech_pad_ms,
    float *out_starts,
    float *out_ends,
    int max_segments) {
    if (!wlib || !vad_model_path || !samples || n_samples <= 0 || !out_starts || !out_ends || max_segments <= 0) return -1;
    void *vctx = strix_whisper_vad_open(vad_model_path, n_threads);
    if (!vctx) return -2;
    int out = strix_whisper_vad_detect_with_ctx(
        vctx, samples, n_samples, threshold, min_speech_ms, min_silence_ms, max_speech_s, speech_pad_ms,
        out_starts, out_ends, max_segments
    );
    strix_whisper_vad_close(vctx);
    return out;
}
