import ctypes, random, sys, glob
from tokenizers import Tokenizer
L = ctypes.CDLL("/tmp/tok.so"); L.lfm_tok_open.restype = ctypes.c_void_p; L.lfm_tok_open.argtypes=[ctypes.c_char_p]
L.lfm_tok_encode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
L.lfm_tok_bytes.restype = ctypes.POINTER(ctypes.c_char); L.lfm_tok_bytes.argtypes=[ctypes.c_void_p,ctypes.c_int,ctypes.c_void_p]
T = L.lfm_tok_open(b"Resources/tokenizer.bin"); ref = Tokenizer.from_file(sys.argv[1])
def enc(s, c=1):
    b = s.encode(); buf = (ctypes.c_int32 * (len(b) + 8))(); n = L.lfm_tok_encode(T, b, len(b), c, buf, len(b) + 8); return list(buf[:n])
def dec(ids):
    o=b""
    for i in ids: n=ctypes.c_int(); p=L.lfm_tok_bytes(T,i,ctypes.byref(n)); o+=p[:n.value]
    return o
random.seed(1); bad = n = 0
pool = ["'", "'S", "'ll", "'RE", "'ſ", " ", "  ", "\n", "\r\n", "\t", "\u00a0", "\u3000", "123", "4567", "½", "٣", "Ⅷ", "a", "Merhaba", "ğüşıöç", "İ", "é", "e\u0301", "中文", "日本語", "العربية", "हिन्दी", "ไทย", "👍🏽", "👨‍👩‍👧", "<think>", "</think>", "<|im_end|>", "<|im_start|>", "<", "|", "!!", "...", "{}", "\\frac{1}{2}", "$x^2$", "def f(x):\n    return x", "\x00", "\x1c", "\u200b", "\ufeff", "_", "-", "ß", "ʼ", "́"]
def chk(s):
    global bad, n
    n += 1; a, b = enc(s), ref.encode(s, add_special_tokens=False).ids
    if a != b:
        bad += 1
        if bad < 9: print(repr(s[:100]), a[:20], b[:20])
    if dec(a) != s.encode(): print("DECODE", repr(s[:60])); bad += 1
for _ in range(60000): chk("".join(random.choice(pool) for _ in range(random.randint(1, 9))))
for _ in range(20000): chk("".join(chr(random.choice([random.randint(1,0x2ff),random.randint(0x300,0xd7ff),random.randint(0xe000,0x1ffff)])) for _ in range(random.randint(1,14))))
for f in glob.glob("/home/claude/dl/**/*", recursive=True):
    if f.endswith((".md",".py",".mm",".metal",".swift",".ts",".tsx",".json",".cpp",".jinja")) and "tokenizer" not in f:
        try: s=open(f,encoding="utf-8").read()
        except Exception: continue
        if 0<len(s)<400000: chk(s)
print("checked", n, "different", bad)
