#ifndef HAMS_LLAMA_BRIDGE_H
#define HAMS_LLAMA_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/// Run one chat completion with the on-device GGUF model (llama.cpp).
/// The model + context are loaded once and cached between calls.
/// Returns a malloc'd UTF-8 string the caller must release with
/// hams_llama_free(), or NULL on any failure (missing/corrupt model,
/// decode error) so the caller can fall back to deterministic enhance.
/// Text never leaves the device.
char * hams_llama_chat(const char * model_path,
                       const char * system_prompt,
                       const char * user_text,
                       int max_tokens);

void hams_llama_free(char * ptr);

/// Load model + decode/cache the static system-prompt KV prefix so the
/// first Enhance tap only prefills the user's sentence. Safe to call
/// repeatedly; no-op if already warm for this model+prompt.
void hams_llama_warm(const char * model_path, const char * system_prompt);

/// Drop the cached model/context (e.g. after the model file is deleted).
void hams_llama_unload(void);

#ifdef __cplusplus
}
#endif

#endif
