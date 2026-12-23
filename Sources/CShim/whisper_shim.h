// Thin C shim around libwhisper (whisper.cpp >= 1.9.x), loaded at runtime with dlopen.
// The app builds and runs without libwhisper; transcription falls back to whisper-cli.
#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Tries to dlopen libwhisper. `extra_path` may be NULL. Returns true when usable.
bool strix_whisper_load(const char *extra_path);
/// Path of the loaded library, or NULL.
const char *strix_whisper_loaded_path(void);
/// Version string reported by libwhisper, or NULL.
const char *strix_whisper_version(void);
/// Most recent error/warning message emitted by libwhisper/ggml, or empty string.
const char *strix_whisper_last_error(void);
/// Clears the captured last error buffer.
void strix_whisper_clear_last_error(void);

/// Creates a whisper_context from a ggml .bin model file. Returns NULL on failure.
void *strix_whisper_init(const char *model_path, bool use_gpu, bool flash_attn, int gpu_device);
void strix_whisper_free(void *ctx);

/// Language helpers.
int strix_whisper_lang_max_id(void);
const char *strix_whisper_lang_str(int id);

/// Runs mel + language auto-detection on 16 kHz mono float samples.
/// Writes up to `max_langs` probabilities into `out_probs` (indexed by lang id).
/// Returns the top language id (>= 0), or negative on failure.
int strix_whisper_detect_language(
    void *ctx,
    const float *samples,
    int n_samples,
    int n_threads,
    float *out_probs,
    int max_langs);

typedef struct {
    int n_threads;
    int beam_size;             // <= 1 => greedy (best_of=1); > 1 => beam search
    int max_context;           // -1 default, 0 no previous text context, >0 limit
    int max_len;               // 0 disabled, else max chars per segment
    bool split_on_word;
    bool token_timestamps;
    bool suppress_nst;
    bool carry_initial_prompt;
    bool no_context;
    float no_speech_thold;
    float entropy_thold;
    float logprob_thold;
    const char *language;      // NULL or "auto" for auto-detect
    const char *initial_prompt;// NULL if none
    const char *vad_model_path;// NULL to disable internal Silero VAD
    float vad_threshold;
    int vad_min_speech_ms;
    int vad_min_silence_ms;
    float vad_max_speech_s;
    int vad_speech_pad_ms;
    int audio_ctx;             // 0 = full 30 s encoder window; >0 = shorter window (frames, 50 per second)
} strix_whisper_run_config;

typedef void (*strix_whisper_segment_cb)(int seg_index, void *user_data);
typedef void (*strix_whisper_progress_cb)(int progress_pct, void *user_data);
typedef bool (*strix_whisper_abort_cb)(void *user_data);

/// Runs full transcription on 16 kHz mono float samples. Returns 0 on success.
int strix_whisper_transcribe(
    void *ctx,
    const float *samples,
    int n_samples,
    const strix_whisper_run_config *cfg,
    strix_whisper_segment_cb seg_cb,
    strix_whisper_progress_cb prog_cb,
    strix_whisper_abort_cb abort_cb,
    void *user_data);

/// Segment & token inspection (valid after strix_whisper_transcribe until next call).
int strix_whisper_n_segments(void *ctx);
int strix_whisper_lang_id(void *ctx);
int64_t strix_whisper_segment_t0(void *ctx, int i_seg);
int64_t strix_whisper_segment_t1(void *ctx, int i_seg);
const char *strix_whisper_segment_text(void *ctx, int i_seg);
float strix_whisper_segment_no_speech_prob(void *ctx, int i_seg);
int strix_whisper_segment_n_tokens(void *ctx, int i_seg);

const char *strix_whisper_token_text(void *ctx, int i_seg, int i_tok);
float strix_whisper_token_p(void *ctx, int i_seg, int i_tok);
int64_t strix_whisper_token_t0(void *ctx, int i_seg, int i_tok);
int64_t strix_whisper_token_t1(void *ctx, int i_seg, int i_tok);
bool strix_whisper_token_is_special(void *ctx, int i_seg, int i_tok);

/// Reusable Silero VAD context (avoids reloading the model on every 10-minute audio block).
void *strix_whisper_vad_open(const char *vad_model_path, int n_threads);
void strix_whisper_vad_close(void *vctx);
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
    int max_segments);

/// Standalone neural Silero VAD using libwhisper's whisper_vad_* API.
/// Writes detected speech intervals (in seconds) into `out_starts` and `out_ends`.
/// Returns number of segments written, or negative on error.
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
    int max_segments);

#ifdef __cplusplus
}
#endif
