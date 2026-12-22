// LFM3's tokenizer (byte-level BPE), checked against Hugging Face's tokenizers.
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct lfm_tokenizer lfm_tokenizer;
lfm_tokenizer* lfm_tok_open(const char* path);  // tokenizer.bin; NULL on failure
void lfm_tok_close(lfm_tokenizer* t);
// UTF-8 text to ids. control: 1 reads <|im_start|> and the like as control tokens (for the chat template only), 0 as plain
// text (for what people type). Returns the count; writes at most cap ids.
int lfm_tok_encode(const lfm_tokenizer* t, const char* text, size_t len, int control, int32_t* out, int cap);
const char* lfm_tok_bytes(const lfm_tokenizer* t, int32_t id, int* len);  // a token's bytes (may be part of a character)
int lfm_tok_special(const lfm_tokenizer* t, int32_t id);
#ifdef __cplusplus
}
#endif
