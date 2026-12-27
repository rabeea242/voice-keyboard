// llama.cpp runtime for Ai Enhance (Qwen2.5-Instruct GGUF, on-device).
// Pinned llama.cpp b6000 is built for arm64 iOS in CI
// (Scripts/build-tinyasr.sh) and linked as static libraries.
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

void unload_locked() {
    if (g_ctx) { llama_free(g_ctx); g_ctx = nullptr; }
    if (g_model) { llama_model_free(g_model); g_model = nullptr; }
    g_model_path.clear();
}

bool ensure_loaded(const char * model_path) {
    if (g_model && g_ctx && g_model_path == model_path) return true;
    unload_locked();

    if (!g_backend_ready) {
        // CPU-only build (no Metal/BLAS): their static registrars run at
        // process load and are the prime suspect for the 0.3.4
        // crash-on-launch. Backend init happens here, lazily, on the
        // first Enhance tap — never at app launch.
        llama_backend_init();
        g_backend_ready = true;
    }

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0; // CPU only: no Metal (see above).
    g_model = llama_model_load_from_file(model_path, mparams);
    if (!g_model) return false;

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = 4096;
    cparams.n_batch = 1024;
    cparams.n_threads = 4;
    cparams.n_threads_batch = 4;
    g_ctx = llama_init_from_model(g_model, cparams);
    if (!g_ctx) {
        unload_locked();
        return false;
    }
    g_model_path = model_path;
    return true;
}

} // namespace

static char * hams_llama_chat_impl(const char * model_path,
                                  const char * system_prompt,
                                  const char * user_text,
                                  int max_tokens) {
    if (!model_path || !system_prompt || !user_text) return nullptr;
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!ensure_loaded(model_path)) return nullptr;

    const llama_vocab * vocab = llama_model_get_vocab(g_model);

    // Build the chat prompt with the model's own template (Qwen ChatML).
    const llama_chat_message chat[] = {
        {"system", system_prompt},
        {"user", user_text},
    };
    const char * tmpl = llama_model_chat_template(g_model, nullptr);
    std::vector<char> formatted(8192);
    int32_t len = llama_chat_apply_template(tmpl, chat, 2, true,
                                            formatted.data(),
                                            (int32_t)formatted.size());
    if (len < 0) return nullptr;
    if (len > (int32_t)formatted.size()) {
        formatted.resize(len);
        len = llama_chat_apply_template(tmpl, chat, 2, true,
                                        formatted.data(),
                                        (int32_t)formatted.size());
        if (len < 0) return nullptr;
    }
    const std::string prompt(formatted.data(), (size_t)len);

    const int n_prompt = -llama_tokenize(vocab, prompt.c_str(),
                                         (int32_t)prompt.size(),
                                         nullptr, 0, true, true);
    if (n_prompt <= 0 || n_prompt > 3072) return nullptr;
    std::vector<llama_token> tokens(n_prompt);
    if (llama_tokenize(vocab, prompt.c_str(), (int32_t)prompt.size(),
                       tokens.data(), (int32_t)tokens.size(),
                       true, true) < 0) {
        return nullptr;
    }

    llama_memory_clear(llama_get_memory(g_ctx), true);

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler * smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(smpl, llama_sampler_init_top_k(40));
    llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.9f, 1));
    llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.15f));
    llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));

    std::string output;
    // Hard deadline: CPU inference in the background must never hang
    // the keyboard. Past it, return partial output if usable, else
    // nullptr so the caller falls back to deterministic enhance.
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::seconds(25);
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
    if (!ok || output.empty()) return nullptr;

    char * result = (char *)malloc(output.size() + 1);
    if (!result) return nullptr;
    memcpy(result, output.c_str(), output.size() + 1);
    return result;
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
        return hams_llama_chat_impl(model_path, system_prompt, user_text, max_tokens);
    } catch (...) {
        return nullptr; // caller falls back to deterministic enhance
    }
}
