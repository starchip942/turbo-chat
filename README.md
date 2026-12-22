# Turbo Chat

A private iPad chat app around Liquid AI's [lfm3-metal](https://github.com/Liquid4All/lfm3-metal) engine: LFM3-1.7B (Q4_0) and
LFM3-VL-2B with their DFlash2 drafters, on the M5's Neural Accelerators through Metal 4. Needs an M5 iPad and iPadOS 27.

- `Core/convert.cpp`: Liquid's GGUF files to the engine's files on the device; same bytes as Liquid's `lfm.py`.
- `Core/tokenizer.cpp`: the tokenizer; same ids as Hugging Face's on 82,909 test texts.
- `patches/engine.patch`: long prompts in chunks, earlier turns remembered, stopping, speed settings chosen at run time.
- `scripts/fetch_engine.sh`: gets the engine at a pinned version. lfm3-metal has no license file, so its code isn't copied here.

The build (GitHub Actions) makes an unsigned IPA; it is signed Ad Hoc afterwards. The engine only runs on a real M5 iPad.
