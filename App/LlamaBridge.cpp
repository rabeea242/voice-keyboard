// llama.cpp runtime for Ai Enhance (Qwen2.5-Instruct GGUF, on-device).
// Pinned llama.cpp b6000 is built for arm64 iOS in CI
// (Scripts/build-tinyasr.sh) and linked as static libraries.
//
// Speed (Rabee: ~20s Enhance unacceptable, target 1-2s, 2026-12-27):
// Metal GPU cannot help — Enhance runs while HAMS is backgrounded in
// the chat app and iOS forbids background GPU work. CPU speed comes
// from: fast 1.5B model option, static system-prompt KV prefix cached
// between taps (only the user's sentence is prefilled), model warmed
// on Activate, greedy sampling, small context, tight output budget.
#include "LlamaBridge.h"

#include "llama.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>
#include <chrono>

namespace {

std::mutex g_mutex;
llama_model * g_model = nullptr;
llama_context * g_ctx = nullptr;
std::string g_model_path;
bool g_backend_ready = false;
std::string g_prefix_key;
int g_prefix_len = 0;

void unload_locked() {
    if (g_ctx) { llama_free(g_ctx); g_ctx = nullptr; }
    if (g_model) { llama_model_free(g_model); g_model = nullptr; }
    g_model_path.clear();
    g_prefix_key.clear();
    g_prefix_len = 0;
}

bool ensure_loaded(const char * model_path) {
    if (g_model && g_ctx && g_model_path == model_path) return true;
    unload_locked();
    if (!g_backend_ready) {
        // CPU-only build (no Metal/BLAS): lazy backend init on first
        // Enhance/warm, never at app launch (0.3.4 crash suspect).
        llama_backend_init();
        g_backend_ready = true;
    }
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0; // CPU only: background GPU is forbidden.
    g_model = llama_model_load_from_file(model_path, mparams);
    if (!g_model) return false;
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = 1536;
    cparams.n_batch = 512;
    cparams.n_ubatch = 512;
    cparams.n_threads = 4;
    cparams.n_threads_batch = 6;
    g_ctx = llama_init_from_model(g_model, cparams);
    if (!g_ctx) { unload_locked(); return false; }
    g_model_path = model_path;
    return true;
}

std::vector<llama_token> tokenize_text(const std::string & text) {
    const llama_vocab * vocab = llama_model_get_vocab(g_model);
    int n = -llama_tokenize(vocab, text.c_str(), (int32_t)text.size(),
                            nullptr, 0, true, true);
    if (n <= 0) return {};
    std::vector<llama_token> tokens(n);
    if (llama_tokenize(vocab, text.c_str(), (int32_t)text.size(),
                       tokens.data(), n, true, true) < 0) return {};
    return tokens;
}

/// Ensure KV holds exactly the static system prefix (Qwen ChatML).
/// Returns prefix length, or -1. Later calls only drop user tokens.
int ensure_prefix(const char * system_prompt) {
    const std::string key = g_model_path + "\n" + system_prompt;
    if (g_prefix_key == key && g_prefix_len > 0) {
        llama_memory_seq_rm(llama_get_memory(g_ctx), 0, g_prefix_len, -1);
        return g_prefix_len;
    }
    const std::string prefix =
        std::string("<|im_start|>system\n") + system_prompt +
        "<|im_end|>\n<|im_start|>user\n";
    auto tokens = tokenize_text(prefix);
    if (tokens.empty() || (int)tokens.size() > 1024) return -1;
    llama_memory_clear(llama_get_memory(g_ctx), true);
    llama_batch batch = llama_batch_get_one(tokens.data(),
                                            (int32_t)tokens.size());
    if (llama_decode(g_ctx, batch) != 0) return -1;
    g_prefix_key = key;
    g_prefix_len = (int)tokens.size();
    return g_prefix_len;
}

char * chat_impl(const char * model_path, const char * system_prompt,
                 const char * user_text, int max_tokens) {
    if (!model_path || !system_prompt || !user_text) return nullptr;
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!ensure_loaded(model_path)) return nullptr;
    if (ensure_prefix(system_prompt) < 0) return nullptr;
    const llama_vocab * vocab = llama_model_get_vocab(g_model);
    const std::string suffix = std::string(user_text) +
        "<|im_end|>\n<|im_start|>assistant\n";
    auto tokens = tokenize_text(suffix);
    if (tokens.empty() || (int)tokens.size() > 1024) return nullptr;

    llama_sampler * smpl = llama_sampler_init_greedy();
    std::string output;
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::seconds(12);
    llama_batch batch = llama_batch_get_one(tokens.data(),
                                            (int32_t)tokens.size());
    bool ok = true;
    for (int generated = 0; generated < max_tokens; ) {
        if (std::chrono::steady_clock::now() > deadline) break;
        if (llama_decode(g_ctx, batch) != 0) { ok = false; break; }
        llama_token next = llama_sampler_sample(smpl, g_ctx, -1);
        if (llama_vocab_is_eog(vocab, next)) break;
        char piece[256];
        int n = llama_token_to_piece(vocab, next, piece, sizeof(piece),
                                     0, true);
        if (n < 0) { ok = false; break; }
        output.append(piece, (size_t)n);
        batch = llama_batch_get_one(&next, 1);
        generated++;
    }
    llama_sampler_free(smpl);
    if (!ok) { g_prefix_key.clear(); g_prefix_len = 0; }
    if (!ok || output.empty()) return nullptr;
    char * result = (char *)malloc(output.size() + 1);
    if (!result) return nullptr;
    memcpy(result, output.c_str(), output.size() + 1);
    return result;
}

} // namespace

extern "C" void hams_llama_warm(const char * model_path,
                                const char * system_prompt) {
    if (!model_path || !system_prompt) return;
    try {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (ensure_loaded(model_path)) ensure_prefix(system_prompt);
    } catch (...) {}
}

extern "C" void hams_llama_free(char * ptr) { free(ptr); }

extern "C" void hams_llama_unload(void) {
    std::lock_guard<std::mutex> lock(g_mutex);
    unload_locked();
}

extern "C" char * hams_llama_chat(const char * model_path,
                                  const char * system_prompt,
                                  const char * user_text,
                                  int max_tokens) {
    try {
        return chat_impl(model_path, system_prompt, user_text, max_tokens);
    } catch (...) {
        return nullptr;
    }
}
