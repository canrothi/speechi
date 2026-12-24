// Minimal C shim around whisper.cpp for ctypes. whisper.cpp struct layouts stay on the C side.
// Built by build.sh into libspeechi_whisper.dylib (whisper.cpp + ggml + Metal linked statically).
#include "whisper.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    struct whisper_context *ctx;
    char *text;  // UTF-8 result of the last sw_transcribe call
    size_t cap;
} sw_ctx;

// Keep protocol-clean stderr: only warnings and errors (ggml levels: 3 = warn, 4 = error).
static void sw_log(int level, const char *text, void *user) {
    (void)user;
    if (level >= 3) fputs(text, stderr);
}

void *sw_load(const char *model_path, int use_gpu) {
    whisper_log_set((ggml_log_callback)sw_log, NULL);
    struct whisper_context_params cp = whisper_context_default_params();
    cp.use_gpu = use_gpu != 0;
    cp.flash_attn = 1;  // as whisper-cli does by default
    struct whisper_context *ctx = whisper_init_from_file_with_params(model_path, cp);
    if (!ctx) return NULL;
    sw_ctx *s = (sw_ctx *)calloc(1, sizeof(sw_ctx));
    if (!s) { whisper_free(ctx); return NULL; }
    s->ctx = ctx;
    return s;
}

// Greedy, best_of 1, no timestamps, temperature fallback disabled. language "" or "auto" = detection.
// Returns NULL on failure; otherwise text owned by the context until the next call.
const char *sw_transcribe(void *handle, const float *pcm, int n, const char *language, int threads) {
    sw_ctx *s = (sw_ctx *)handle;
    if (!s || (n > 0 && !pcm)) return NULL;
    struct whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = threads > 0 ? threads : 4;
    p.language = (language && language[0]) ? language : "auto";
    p.translate = 0;
    p.no_timestamps = 1;
    p.single_segment = 0;
    p.greedy.best_of = 1;
    p.temperature = 0.0f;
    p.temperature_inc = 0.0f;
    p.print_progress = p.print_realtime = p.print_special = p.print_timestamps = 0;
    if (whisper_full(s->ctx, p, pcm, n) != 0) return NULL;
    size_t need = 1;
    int segments = whisper_full_n_segments(s->ctx);
    for (int i = 0; i < segments; i++) need += strlen(whisper_full_get_segment_text(s->ctx, i));
    if (need > s->cap) {
        char *grown = (char *)realloc(s->text, need);
        if (!grown) return NULL;
        s->text = grown; s->cap = need;
    }
    s->text[0] = 0;
    for (int i = 0; i < segments; i++) strcat(s->text, whisper_full_get_segment_text(s->ctx, i));
    return s->text;
}

void sw_free(void *handle) {
    sw_ctx *s = (sw_ctx *)handle;
    if (!s) return;
    if (s->ctx) whisper_free(s->ctx);
    free(s->text);
    free(s);
}
