#include "convert.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

// Results must match numpy's to the bit: compile with -ffp-contract=off.
namespace {
using f16 = _Float16;
using std::string;
[[noreturn]] void fail(const string& m) { throw std::runtime_error(m); }

struct Map {  // a file mapped whole
  uint8_t* p = nullptr;
  size_t n = 0;
  int fd = -1;
  Map(const string& path, size_t create = 0) {
    fd = create ? open(path.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0644) : open(path.c_str(), O_RDONLY);
    if (fd < 0) fail("cannot open " + path);
    if (create && ftruncate(fd, off_t(create)) != 0) { close(fd); fail("not enough free storage"); }
    struct stat s;
    fstat(fd, &s);
    n = size_t(s.st_size);
    void* m = mmap(nullptr, n, create ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) { close(fd); fail("cannot map " + path); }
    p = (uint8_t*)m;
  }
  Map(const Map&) = delete;
  ~Map() { if (p) munmap(p, n); if (fd >= 0) close(fd); }
};

enum { F32 = 0, F16 = 1, Q4_0 = 2, Q8_0 = 8, Q6_K = 14 };
struct Tensor { int type; size_t K, N; const uint8_t* data; };

struct Gguf {
  Map m;
  std::map<string, Tensor> t;
  size_t at = 0;
  template <class T> T rd() {
    if (at + sizeof(T) > m.n) fail("a damaged model file");
    T v; memcpy(&v, m.p + at, sizeof(T)); at += sizeof(T); return v;
  }
  string str() {
    const uint64_t n = rd<uint64_t>();
    if (n > m.n - at) fail("a damaged model file");
    string s((const char*)m.p + at, n); at += n; return s;
  }
  void skip(uint32_t type) {
    static const int size[] = {1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8};
    if (type == 8) { str(); return; }
    if (type == 9) {
      const uint32_t et = rd<uint32_t>(); const uint64_t n = rd<uint64_t>();
      for (uint64_t i = 0; i < n; ++i) skip(et);
      return;
    }
    if (type > 12) fail("a damaged model file");
    at += size[type];
  }
  explicit Gguf(const string& path) : m(path) {
    if (m.n < 24 || memcmp(m.p, "GGUF", 4)) fail("not a GGUF file: " + path);
    at = 4;
    if (rd<uint32_t>() != 3) fail("an unknown GGUF version");
    const uint64_t nt = rd<uint64_t>(), nkv = rd<uint64_t>();
    size_t align = 32;
    for (uint64_t i = 0; i < nkv; ++i) {
      const string k = str(); const uint32_t type = rd<uint32_t>();
      if (k == "general.alignment" && type == 4) { align = rd<uint32_t>(); if (!align) fail("a damaged model file"); }
      else skip(type);
    }
    struct Info { string name; int type; size_t K, N, off; };
    std::vector<Info> infos;
    for (uint64_t i = 0; i < nt; ++i) {
      Info f; f.name = str(); f.K = 1; f.N = 1;
      const uint32_t nd = rd<uint32_t>();
      for (uint32_t d = 0; d < nd; ++d) { const uint64_t v = rd<uint64_t>(); if (d == 0) f.K = v; else f.N *= v; }
      f.type = int(rd<uint32_t>()); f.off = rd<uint64_t>();
      infos.push_back(f);
    }
    const size_t base = (at + align - 1) / align * align;
    for (auto& f : infos) {
      const size_t w = f.K * f.N;
      const size_t bytes = f.type == F32 ? w * 4 : f.type == F16 ? w * 2 : f.type == Q4_0 ? w / 32 * 18 : f.type == Q8_0 ? w / 32 * 34
                         : f.type == Q6_K ? w / 256 * 210 : 0;
      if (!bytes) fail("an unexpected tensor type in " + f.name);
      if (base + f.off + bytes > m.n) fail("an incomplete model file");
      t[f.name] = {f.type, f.K, f.N, m.p + base + f.off};
    }
  }
  const Tensor& get(const string& n) const {
    auto i = t.find(n);
    if (i == t.end()) fail("tensor missing: " + n);
    return i->second;
  }
};

float half_at(const uint8_t* p) { f16 h; memcpy(&h, p, 2); return float(h); }

void row_f32(const Tensor& t, size_t r, float* out) {
  const size_t K = t.K;
  if (t.type == F32) { memcpy(out, t.data + r * K * 4, K * 4); return; }
  if (t.type == F16) { for (size_t i = 0; i < K; ++i) out[i] = half_at(t.data + (r * K + i) * 2); return; }
  if (t.type == Q4_0) {
    const uint8_t* b = t.data + r * (K / 32) * 18;
    for (size_t g = 0; g < K / 32; ++g, b += 18, out += 32) {
      const float d = half_at(b);
      for (int j = 0; j < 16; ++j) {
        out[j] = d * float(int(b[2 + j] & 15) - 8);
        out[j + 16] = d * float(int(b[2 + j] >> 4) - 8);
      }
    }
    return;
  }
  if (t.type == Q8_0) {
    const uint8_t* b = t.data + r * (K / 32) * 34;
    for (size_t g = 0; g < K / 32; ++g, b += 34, out += 32) {
      const float d = half_at(b);
      for (int j = 0; j < 32; ++j) out[j] = float(int8_t(b[2 + j])) * d;
    }
    return;
  }
  const uint8_t* b = t.data + r * (K / 256) * 210;  // Q6_K: ql 128, qh 64, scales 16, d 2
  for (size_t g = 0; g < K / 256; ++g, b += 210, out += 256) {
    const float d = half_at(b + 208);
    for (int i = 0; i < 256; ++i) {
      const int half = i / 128, j = i % 128;
      const int lo = (b[half * 64 + j % 64] >> (j / 64 * 4)) & 15;
      const int hi = (b[128 + half * 32 + j % 32] >> (j / 32 * 2)) & 3;
      const float s = d * float(int8_t(b[192 + i / 16]));
      out[i] = s * float((lo | hi << 4) - 32);
    }
  }
}

// Symmetric int4, groups of 32 (lfm.py's quantize_sym)
void quantize(const float* w, size_t K, uint8_t* codes, uint8_t* scales) {
  for (size_t g = 0; g < K / 32; ++g, w += 32, codes += 16) {
    float big = w[0];
    for (int j = 1; j < 32; ++j) if (std::fabs(w[j]) > std::fabs(big)) big = w[j];
    const f16 d = f16(big / -8.0f);
    memcpy(scales + g * 2, &d, 2);
    const float df = float(d);
    uint8_t q[32];
    for (int j = 0; j < 32; ++j) {
      float v = (df != 0 ? std::nearbyint(w[j] / df) : 0.0f) + 8.0f;
      q[j] = uint8_t(v < 0 ? 0 : v > 15 ? 15 : v);
    }
    for (int j = 0; j < 16; ++j) codes[j] = uint8_t(q[2 * j] | q[2 * j + 1] << 4);
  }
}
void to_half(const float* w, size_t n, uint8_t* out) {
  for (size_t i = 0; i < n; ++i) { const f16 h = f16(w[i]); memcpy(out + 2 * i, &h, 2); }
}

void parallel(size_t n, size_t step, const std::function<void(size_t, size_t)>& f) {
  std::atomic<size_t> next{0};
  std::vector<std::thread> pool;
  const unsigned nt = std::max(1u, std::min(8u, std::thread::hardware_concurrency()));
  for (unsigned i = 0; i < nt; ++i)
    pool.emplace_back([&] { for (size_t a; (a = next.fetch_add(step)) < n;) f(a, std::min(n, a + step)); });
  for (auto& t : pool) t.join();
}

string slurp(const string& path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) fail("missing in the app: " + path);
  std::stringstream s; s << f.rdbuf(); return s.str();
}

struct Out {  // an engine file laid out by its header
  std::map<string, std::pair<size_t, size_t>> at;
  std::map<string, bool> done;
  std::unique_ptr<Map> m;
  Out(const string& path, const string& hdr) {
    std::istringstream s(hdr);
    size_t end = 1 << 16;
    for (string line; std::getline(s, line);) {
      std::istringstream l(line); string k, name; size_t o, n;
      if (l >> k && k == "tensor" && l >> name >> o >> n) at[name] = {o, n}, end = std::max(end, o + (n + 255) / 256 * 256);
    }
    if (at.empty() || hdr.size() >= (1 << 16)) fail("a damaged recipe");
    m = std::make_unique<Map>(path, (end + 16383) / 16384 * 16384);
    memcpy(m->p, hdr.data(), hdr.size());
  }
  uint8_t* put(const string& name, size_t bytes) {
    auto i = at.find(name);
    if (i == at.end() || i->second.second != bytes) fail("the model file does not match the app: " + name);
    done[name] = true;
    return m->p + i->second.first;
  }
  void finish() {
    if (done.size() != at.size()) fail("the model file does not match the app");
    if (msync(m->p, m->n, MS_SYNC) != 0) fail("not enough free storage");
  }
};

struct Row { const Tensor* t; size_t r; };
using Rows = std::vector<Row>;
void add(Rows& v, const Tensor& t) { for (size_t r = 0; r < t.N; ++r) v.push_back({&t, r}); }
void add_rope(Rows& v, const Tensor& t) {  // NeoX rows back to pairs, per head of 128
  for (size_t h = 0; h < t.N / 128; ++h)
    for (size_t i = 0; i < 64; ++i)
      for (size_t s = 0; s < 2; ++s) v.push_back({&t, h * 128 + s * 64 + i});
}
void add_pairs(Rows& v, const Tensor& a, const Tensor& b) { for (size_t r = 0; r < a.N; ++r) v.push_back({&a, r}), v.push_back({&b, r}); }

void put_exact(Out& o, const string& name, const Rows& rows) {  // Q4_0 rows, values untouched
  const size_t K = rows[0].t->K, G = K / 32;
  uint8_t* c = o.put(name, rows.size() * K / 2);
  uint8_t* s = o.put(name + ".scales", rows.size() * G * 2);
  parallel(rows.size(), 256, [&](size_t a, size_t b) {
    for (size_t i = a; i < b; ++i) {
      if (rows[i].t->type != Q4_0) return;  // (checked below)
      const uint8_t* p = rows[i].t->data + rows[i].r * G * 18;
      for (size_t g = 0; g < G; ++g, p += 18) {
        memcpy(s + (i * G + g) * 2, p, 2);
        uint8_t* q = c + (i * G + g) * 16;
        for (int j = 0; j < 8; ++j) {
          q[j] = uint8_t((p[2 + 2 * j] & 15) | (p[3 + 2 * j] & 15) << 4);
          q[j + 8] = uint8_t(p[2 + 2 * j] >> 4 | (p[3 + 2 * j] >> 4) << 4);
        }
      }
    }
  });
  for (auto& r : rows) if (r.t->type != Q4_0) fail("not a Q4_0 model: " + name);
}
void put_q4(Out& o, const string& name, const Rows& rows) {
  const size_t K = rows[0].t->K, G = K / 32;
  uint8_t* c = o.put(name, rows.size() * K / 2);
  uint8_t* s = o.put(name + ".scales", rows.size() * G * 2);
  parallel(rows.size(), 64, [&](size_t a, size_t b) {
    std::vector<float> w(K);
    for (size_t i = a; i < b; ++i) row_f32(*rows[i].t, rows[i].r, w.data()), quantize(w.data(), K, c + i * K / 2, s + i * G * 2);
  });
}
void put_half(Out& o, const string& name, const Rows& rows) {
  const size_t K = rows[0].t->K;
  uint8_t* p = o.put(name, rows.size() * K * 2);
  parallel(rows.size(), 256, [&](size_t a, size_t b) {
    std::vector<float> w(K);
    for (size_t i = a; i < b; ++i) row_f32(*rows[i].t, rows[i].r, w.data()), to_half(w.data(), K, p + i * K * 2);
  });
}
void put_half(Out& o, const string& name, const Tensor& t) { Rows r; add(r, t); put_half(o, name, r); }
void put_norm_rope(Out& o, const string& name, const Tensor& t) {  // a q / k norm: 128 weights, NeoX order -> pairs
  float w[128], v[128];
  if (t.K != 128 || t.N != 1) fail("an unexpected shape: " + name);
  row_f32(t, 0, w);
  for (int i = 0; i < 64; ++i) v[2 * i] = w[i], v[2 * i + 1] = w[64 + i];
  to_half(v, 128, o.put(name, 256));
}
// The vision tower in fp16, as tower.map lays it out: NAME OFFSET BYTES SOURCE..., the sources one after the other
void convert_tower(const string& src, const string& dir, const string& out) {
  Gguf G(src);
  const string hdr = slurp(dir + "tower.hdr");
  std::istringstream map(slurp(dir + "tower.map"));
  string word; size_t size = 0;
  if (!(map >> word >> size) || word != "size" || size < hdr.size()) fail("a damaged recipe");
  Map m(out, size);
  memcpy(m.p, hdr.data(), hdr.size());
  string line;
  std::getline(map, line);
  while (std::getline(map, line)) {
    std::istringstream l(line); string name, s; size_t off, bytes, at = 0;
    l >> name >> off >> bytes;
    std::vector<const Tensor*> ts;
    while (l >> s) ts.push_back(&G.get(s)), at += ts.back()->K * ts.back()->N * 2;
    if (ts.empty() || at != bytes || off + bytes > size) fail("the vision file does not match the app: " + name);
    std::vector<float> w;
    if (name == "v.patch") {  // [1024][3][frame][16 x 16]: the two frames' patches side by side
      const size_t n = ts[0]->K * ts[0]->N / 256;
      for (size_t f = 0; f < 2; ++f) {
        const Tensor t{ts[f]->type, 256, n, ts[f]->data};
        w.resize(256);
        for (size_t r = 0; r < n; ++r) row_f32(t, r, w.data()), to_half(w.data(), 256, m.p + off + (2 * r + f) * 512);
      }
      continue;
    }
    uint8_t* p = m.p + off;
    for (const Tensor* t : ts) {
      w.resize(t->K);
      for (size_t r = 0; r < t->N; ++r, p += t->K * 2) row_f32(*t, r, w.data()), to_half(w.data(), t->K, p);
    }
  }
  if (msync(m.p, m.n, MS_SYNC) != 0) fail("not enough free storage");
}
}  // namespace

int lfm_convert(const char* target_gguf, const char* draft_gguf, const char* tower_gguf, const char* recipe_dir,
                const char* out_target, const char* out_draft, const char* out_tower, void (*progress)(double, void*), void* user, char* err, size_t err_len) {
  try {
    const string dir = string(recipe_dir) + "/";
    auto step = [&](double x) { if (progress) progress(x, user); };
    const string dv = slurp(dir + "dvocab.bin"), he = slurp(dir + "head_err.bin");
    std::vector<int32_t> ids(dv.size() / 4);
    memcpy(ids.data(), dv.data(), dv.size());
    Gguf T(target_gguf), D(draft_gguf);
    Out t(out_target, slurp(dir + "target.hdr")), d(out_draft, slurp(dir + "draft.hdr"));

    // the target
    const Tensor& emb = T.get("token_embd.weight");
    const size_t V = emb.N, H = emb.K;
    std::vector<int32_t> slot(V, -1);
    for (size_t i = 0; i < ids.size(); ++i) { if (ids[i] < 0 || size_t(ids[i]) >= V) fail("a damaged recipe"); slot[ids[i]] = int32_t(i); }
    {
      uint8_t *e = t.put("embed", V * H * 2), *hc = t.put("head", V * H / 2), *hs = t.put("head.scales", V * H / 16);
      uint8_t *lc = d.put("lm_head", ids.size() * H / 2), *ls = d.put("lm_head.scales", ids.size() * H / 16);
      for (size_t part = 0; part < 16; ++part) {
        const size_t a0 = V * part / 16, b0 = V * (part + 1) / 16;
        parallel(b0 - a0, 128, [&](size_t a, size_t b) {
          std::vector<float> w(H), h(H);
          for (size_t r = a0 + a; r < a0 + b; ++r) {
            row_f32(emb, r, w.data());
            to_half(w.data(), H, e + r * H * 2);
            if (slot[r] >= 0) quantize(w.data(), H, lc + size_t(slot[r]) * H / 2, ls + size_t(slot[r]) * H / 16);
            for (size_t i = 0; i < H; ++i) h[i] = half_at(e + (r * H + i) * 2);
            quantize(h.data(), H, hc + r * H / 2, hs + r * H / 16);
          }
        });
        step(0.5 * double(part + 1) / 16);
      }
    }
    memcpy(t.put("head.err", he.size()), he.data(), he.size());
    memcpy(d.put("dvocab", dv.size()), dv.data(), dv.size());
    put_half(t, "final_norm", T.get("output_norm.weight"));
    for (int l = 0; l < 24; ++l) {
      const string b = "blk." + std::to_string(l) + ".", q = "L" + std::to_string(l) + ".";
      auto g = [&](const string& n) -> const Tensor& { return T.get(b + n + ".weight"); };
      put_half(t, q + "op_norm", g("attn_norm")), put_half(t, q + "post_op_norm", g("post_attention_norm"));
      put_half(t, q + "ffn_norm", g("ffn_norm")), put_half(t, q + "post_ffn_norm", g("post_ffw_norm"));
      if (T.t.count(b + "shortconv.conv.weight")) {
        for (const char* n : {"in_proj", "out_proj"}) { Rows r; add(r, g(string("shortconv.") + n)); put_exact(t, q + n, r); }
        put_half(t, q + "conv_w", g("shortconv.conv"));
      } else {
        Rows r;
        for (const char* n : {"attn_q", "attn_k", "attn_v", "attn_gate"}) add(r, g(n));
        put_exact(t, q + "qkvg", r);
        put_half(t, q + "q_norm", g("attn_q_norm")), put_half(t, q + "k_norm", g("attn_k_norm"));
        Rows op; add(op, g("attn_output")); put_exact(t, q + "o_proj", op);
      }
      Rows w13, w2;
      add_pairs(w13, g("ffn_gate"), g("ffn_up")), add(w2, g("ffn_down"));
      put_exact(t, q + "w13", w13), put_exact(t, q + "w2", w2);
      step(0.5 + 0.3 * (l + 1) / 24);
    }

    // the drafter
    auto q4 = [&](const string& name, const char* n) { Rows r; add(r, D.get(n)); put_q4(d, name, r); };
    q4("fc", "fc.weight"), q4("sel_h", "selector_hidden.weight");
    put_half(d, "hidden_norm", D.get("enc.output_norm.weight")), put_half(d, "final_norm", D.get("output_norm.weight"));
    put_half(d, "sel_pred", D.get("selector_predecessor.weight"));
    { Rows r; for (int32_t i : ids) r.push_back({&D.get("selector_successor.weight"), size_t(i)}); put_half(d, "sel_succ", r); }
    step(0.85);
    Rows ctx;
    for (int l = 0; l < 5; ++l) {
      const string b = "blk." + std::to_string(l) + ".", q = "L" + std::to_string(l) + ".";
      auto g = [&](const string& n) -> const Tensor& { return D.get(b + n); };
      put_half(d, q + "in_norm", g("attn_norm.weight")), put_half(d, q + "post_norm", g("ffn_norm.weight"));
      Rows qkv, op, w13, w2;
      add_rope(qkv, g("attn_q.weight")), add_rope(qkv, g("attn_k.weight")), add(qkv, g("attn_v.weight"));
      add_rope(ctx, g("attn_k.weight")), add(ctx, g("attn_v.weight"));
      put_q4(d, q + "qkv", qkv);
      put_norm_rope(d, q + "q_norm", g("attn_q_norm.weight")), put_norm_rope(d, q + "k_norm", g("attn_k_norm.weight"));
      add(op, g("attn_output.weight")), put_q4(d, q + "o_proj", op);
      add_pairs(w13, g("ffn_gate.weight"), g("ffn_up.weight")), put_q4(d, q + "w13", w13);
      add(w2, g("ffn_down.weight")), put_q4(d, q + "w2", w2);
      for (auto [c, n] : {std::pair<const char*, const char*>{"aconv", "attn_conv"}, {"mconv", "ffn_conv"}}) {
        const Tensor& p = g(string(n) + "_proj.weight");
        const size_t NG = H / 16;
        Rows r;
        for (size_t tl = 0; tl < NG / 8; ++tl)
          for (size_t s = 0; s < 2; ++s)
            for (size_t tap = 0; tap < 2; ++tap)
              for (size_t gl = 0; gl < 8; ++gl) r.push_back({&p, s * 2 * NG + tap * NG + 8 * tl + gl});
        if (p.N != r.size()) fail("an unexpected shape: " + q + c);
        put_q4(d, q + c, r);
        put_half(d, q + c + "_base", g(string(n) + "_base"));
      }
      step(0.85 + 0.12 * (l + 1) / 5);
    }
    put_q4(d, "ctx_kv", ctx);
    t.finish(), d.finish();
    if (tower_gguf) convert_tower(tower_gguf, dir, out_tower);
    step(1);
    return 0;
  } catch (const std::exception& x) {
    unlink(out_target), unlink(out_draft);
    if (out_tower) unlink(out_tower);
    if (err && err_len) snprintf(err, err_len, "%s", x.what());
    return -1;
  }
}
