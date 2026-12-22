// The official GGUF files -> the engine's files, on the device. Same bytes as Liquid's lfm.py writes.
#pragma once
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
// recipe_dir holds target.hdr, draft.hdr, head_err.bin and dvocab.bin (and tower.hdr, tower.map).
// tower_gguf and out_tower are for the vision model, else NULL. progress gets 0 .. 1. Returns 0, or -1 with err.
int lfm_convert(const char* target_gguf, const char* draft_gguf, const char* tower_gguf, const char* recipe_dir,
                const char* out_target, const char* out_draft, const char* out_tower, void (*progress)(double, void*), void* user, char* err, size_t err_len);
#ifdef __cplusplus
}
#endif
