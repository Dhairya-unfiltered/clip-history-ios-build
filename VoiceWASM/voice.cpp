// Single-threaded wrapper for the pinned whisper.cpp source.
// Audio is supplied as in-memory Int16 PCM, with no network or audio file.
#include "whisper.h"
#include <emscripten/emscripten.h>
#include <vector>
#include <string>
#include <cmath>
#include <cstdint>

static std::string result;
static std::string error_message;
// One visible, user-initiated WebView session owns the loaded model. Destroying
// that WebView destroys this context and its audio/model memory.
static whisper_context *ctx = nullptr;

extern "C" {
EMSCRIPTEN_KEEPALIVE int clip_prepare() {
    if (ctx) return 0;
    auto params = whisper_context_default_params();
    params.use_gpu = false;
    ctx = whisper_init_from_file_with_params("/voice.bin", params);
    if (!ctx) { error_message = "Could not load offline voice model."; return -3; }
    return 0;
}
EMSCRIPTEN_KEEPALIVE int clip_transcribe(const int16_t *input, int count, const char *lang) {
    result.clear(); error_message.clear();
    if (!input || count < 5600 || count > 480000 || !lang) {
        error_message = "No clear speech detected."; return -1;
    }
    std::string language(lang);
    if (language != "auto" && language != "en" && language != "hi" && language != "gu") {
        error_message = "Unsupported voice language."; return -1;
    }
    std::vector<float> samples(count);
    double power = 0;
    for (int i=0;i<count;i++) { samples[i] = float(input[i])/32768.0f; power += samples[i]*samples[i]; }
    if (std::sqrt(power/count) <= 0.001) { error_message = "No clear speech detected."; return -2; }
    if (clip_prepare() != 0) return -3;
    auto params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.n_threads = 1;
    params.translate = false; params.no_context = true; params.no_timestamps = true;
    params.print_realtime = false; params.print_progress = false;
    params.print_timestamps = false; params.print_special = false;
    params.suppress_blank = true; params.suppress_nst = true;
    // "auto" recognizes speech after automatic detection; detect_language=true only detects.
    params.detect_language = false; params.language = language.c_str();
    int status = whisper_full(ctx, params, samples.data(), count);
    if (!status) {
        for (int i=0;i<whisper_full_n_segments(ctx);i++) {
            const char *text = whisper_full_get_segment_text(ctx,i);
            if (text) result += text;
        }
    }
    if (status || result.empty()) { error_message = "No clear speech detected. Try again."; return -4; }
    return 0;
}
EMSCRIPTEN_KEEPALIVE const char *clip_result() { return result.c_str(); }
EMSCRIPTEN_KEEPALIVE const char *clip_error() { return error_message.c_str(); }
}
