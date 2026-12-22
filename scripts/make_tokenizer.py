"""tokenizer.json -> Resources/tokenizer.bin, and Unicode ranges -> Core/unicode_ranges.h. Run once: python3 make_tokenizer.py tokenizer.json"""
import json, struct, sys, regex, os
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
t = json.load(open(sys.argv[1], encoding="utf-8")); m = t["model"]
bs = list(range(33, 127)) + list(range(161, 173)) + list(range(174, 256)); cs = bs[:]; n = 0
for b in range(256):
    if b not in bs: bs.append(b); cs.append(256 + n); n += 1
back = {chr(c): b for b, c in zip(bs, cs)}
raw = lambda s: bytes(back[c] for c in s)
vocab = sorted(m["vocab"].items(), key=lambda x: x[1]); assert [i for _, i in vocab] == list(range(len(vocab)))
out = bytearray(b"LTK1" + struct.pack("<III", len(vocab), len(m["merges"]), len(t["added_tokens"])))
for s, _ in vocab: b = raw(s); out += struct.pack("<H", len(b)) + b
for p in m["merges"]:
    a, b = p if isinstance(p, list) else p.split(" ")
    out += struct.pack("<III", m["vocab"][a], m["vocab"][b], m["vocab"][a + b])
for a in t["added_tokens"]: b = a["content"].encode(); out += struct.pack("<IBH", a["id"], a["special"], len(b)) + b
open(root + "/Resources/tokenizer.bin", "wb").write(out)
def ranges(p):
    r, rx = [], regex.compile(p)
    for c in range(0x110000):
        if 0xD800 <= c < 0xE000 or not rx.match(chr(c)): continue
        if r and r[-1][1] == c - 1: r[-1][1] = c
        else: r.append([c, c])
    return r
with open(root + "/Core/unicode_ranges.h", "w") as f:
    f.write("// Made by scripts/make_tokenizer.py\n#pragma once\n#include <cstdint>\n")
    for name, p in (("kLetters", r"\p{L}"), ("kNumbers", r"\p{N}")):
        f.write(f"static const uint32_t {name}[][2] = {{" + ",".join(f"{{{a},{b}}}" for a, b in ranges(p)) + "};\n")
print(len(out), "bytes")
