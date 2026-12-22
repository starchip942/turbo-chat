#include "tokenizer.h"

#include <algorithm>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>
#include <queue>

#include "unicode_ranges.h"

namespace {
template <size_t N> bool in(const uint32_t (&r)[N][2], uint32_t c) {
  size_t a = 0, b = N;
  while (a < b) { const size_t m = (a + b) / 2; if (c < r[m][0]) b = m; else if (c > r[m][1]) a = m + 1; else return true; }
  return false;
}
bool space(uint32_t c) {
  return (c >= 9 && c <= 13) || c == 32 || c == 0x85 || c == 0xA0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200A) || c == 0x2028 ||
         c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000;
}
enum { OTHER = 0, LETTER = 1, NUMBER = 2, SPACE = 3, NEWLINE = 4 };
struct Ch { uint32_t c; uint32_t at; uint8_t k; };
}  // namespace

struct lfm_tokenizer {
  std::vector<std::string> bytes;  // by id
  std::vector<uint8_t> special;
  std::unordered_map<std::string_view, int32_t> vocab;
  struct Merge { int32_t rank, id; };
  std::unordered_map<uint64_t, Merge> merges;
  std::vector<std::pair<std::string, int32_t>> added;
  int32_t byte_id[256];

  void word(std::string_view w, std::vector<int32_t>& out) const {
    if (auto i = vocab.find(w); i != vocab.end()) { out.push_back(i->second); return; }
    struct Sym { int32_t id; int prev, next; };
    struct Item { int32_t rank; int at; int32_t a, b, id; bool operator<(const Item& o) const { return rank != o.rank ? rank > o.rank : at > o.at; } };
    std::vector<Sym> s(w.size());
    for (int i = 0; i < int(w.size()); ++i) s[i] = {byte_id[uint8_t(w[i])], i - 1, i + 1 < int(w.size()) ? i + 1 : -1};
    std::priority_queue<Item> q;
    auto push = [&](int i) {
      if (i < 0 || s[i].next < 0) return;
      const int32_t a = s[i].id, b = s[s[i].next].id;
      if (auto m = merges.find(uint64_t(uint32_t(a)) << 32 | uint32_t(b)); m != merges.end()) q.push({m->second.rank, i, a, b, m->second.id});
    };
    for (int i = 0; i < int(s.size()); ++i) push(i);
    while (!q.empty()) {
      const Item t = q.top(); q.pop();
      const int j = s[t.at].next;
      if (s[t.at].id != t.a || j < 0 || s[j].id != t.b) continue;
      s[t.at].id = t.id, s[t.at].next = s[j].next, s[j].id = -1;
      if (s[j].next >= 0) s[s[j].next].prev = t.at;
      push(s[t.at].prev), push(t.at);
    }
    for (int i = 0; i >= 0 && i < int(s.size()); i = s[i].next) out.push_back(s[i].id);
  }

  void plain(std::string_view t, std::vector<int32_t>& out) const {
    std::vector<Ch> v;
    v.reserve(t.size() + 1);
    for (size_t i = 0; i < t.size();) {
      const uint8_t b = uint8_t(t[i]);
      uint32_t c = b; int n = 1;
      if (b >= 0xF0) c = b & 7, n = 4; else if (b >= 0xE0) c = b & 15, n = 3; else if (b >= 0xC0) c = b & 31, n = 2;
      for (int j = 1; j < n && i + j < t.size(); ++j) c = c << 6 | (uint8_t(t[i + j]) & 63);
      const uint8_t k = c == '\n' || c == '\r' ? NEWLINE : space(c) ? SPACE : in(kLetters, c) ? LETTER : in(kNumbers, c) ? NUMBER : OTHER;
      v.push_back({c, uint32_t(i), k});
      i += n;
    }
    const size_t n = v.size();
    v.push_back({0, uint32_t(t.size()), 99});
    // the split pattern's alternatives, in order
    for (size_t i = 0; i < n;) {
      size_t e = i;
      auto lo = [&](size_t j) -> uint32_t { const uint32_t c = v[j].c; return j >= n ? 0 : c == 0x17F ? 's' : c < 128 ? (c | 32) : 0; };
      if (v[i].c == '\'' && i + 1 < n) {
        const uint32_t a = lo(i + 1), b = i + 2 < n ? lo(i + 2) : 0;
        if (v[i + 1].k == LETTER) {
          if (a == 's' || a == 't') e = i + 2;
          else if ((a == 'r' && b == 'e') || (a == 'v' && b == 'e')) e = i + 3;
          else if (a == 'm') e = i + 2;
          else if (a == 'l' && b == 'l') e = i + 3;
          else if (a == 'd') e = i + 2;
        }
      }
      if (e == i) {
        size_t j = i + ((v[i].k == OTHER || v[i].k == SPACE) ? 1 : 0);
        if (v[j].k == LETTER) { while (v[j].k == LETTER) ++j; e = j; }
      }
      if (e == i && v[i].k == NUMBER) { while (e < i + 3 && v[e].k == NUMBER) ++e; }
      if (e == i) {
        size_t j = i + (v[i].c == ' ' ? 1 : 0);
        if (v[j].k == OTHER) { while (v[j].k == OTHER) ++j; while (v[j].k == NEWLINE) ++j; e = j; }
      }
      if (e == i) {  // white space
        size_t j = i, last = 0;
        while (v[j].k == SPACE || v[j].k == NEWLINE) { ++j; if (v[j - 1].k == NEWLINE) last = j; }
        if (last) e = last;
        else if (j == n || j - i == 1) e = j;
        else e = j - 1;
      }
      word(t.substr(v[i].at, v[e].at - v[i].at), out);
      i = e;
    }
  }
};

lfm_tokenizer* lfm_tok_open(const char* path) {
  std::ifstream f(path, std::ios::binary);
  std::string d((std::istreambuf_iterator<char>(f)), {});
  if (d.size() < 16 || memcmp(d.data(), "LTK1", 4)) return nullptr;
  size_t at = 4; bool ok = true;
  auto rd = [&](auto v) { if (at + sizeof v > d.size()) { ok = false; return decltype(v)(0); } memcpy(&v, d.data() + at, sizeof v); at += sizeof v; return v; };
  const uint32_t nv = rd(0u), nm = rd(0u), na = rd(0u);
  auto* t = new lfm_tokenizer;
  auto str = [&](size_t n) { if (at + n > d.size()) { ok = false; return std::string(); } std::string s = d.substr(at, n); at += n; return s; };
  for (uint32_t i = 0; i < nv && ok; ++i) { const uint16_t n = rd(uint16_t(0)); t->bytes.push_back(str(n)); }
  t->special.assign(nv, 0);
  t->merges.reserve(nm * 2);
  for (uint32_t i = 0; i < nm && ok; ++i) {
    const uint32_t a = rd(0u), b = rd(0u), c = rd(0u);
    t->merges[uint64_t(a) << 32 | b] = {int32_t(i), int32_t(c)};
  }
  for (uint32_t i = 0; i < na && ok; ++i) {
    const uint32_t id = rd(0u); const uint8_t sp = rd(uint8_t(0)); const uint16_t n = rd(uint16_t(0));
    if (id > 1 << 20) { ok = false; break; }
    std::string s = str(n);
    if (t->bytes.size() <= id) t->bytes.resize(id + 1), t->special.resize(id + 1, 0);
    t->bytes[id] = s, t->special[id] = sp, t->added.push_back({s, int32_t(id)});
  }
  if (!ok) { delete t; return nullptr; }
  std::fill(t->byte_id, t->byte_id + 256, 0);
  t->vocab.reserve(nv * 2);
  for (uint32_t i = 0; i < nv; ++i) {
    t->vocab.emplace(t->bytes[i], int32_t(i));
    if (t->bytes[i].size() == 1) t->byte_id[uint8_t(t->bytes[i][0])] = int32_t(i);
  }
  std::sort(t->added.begin(), t->added.end(), [](auto& a, auto& b) { return a.first.size() > b.first.size(); });
  return t;
}
void lfm_tok_close(lfm_tokenizer* t) { delete t; }

int lfm_tok_encode(const lfm_tokenizer* t, const char* text, size_t len, int control, int32_t* out, int cap) {
  std::vector<int32_t> ids;
  std::string_view s(text, len);
  if (!control) t->plain(s, ids);
  else
    for (size_t from = 0, i = 0; i <= s.size();) {
      const std::pair<std::string, int32_t>* hit = nullptr;
      if (i < s.size())
        for (auto& a : t->added) if (!a.first.empty() && a.first[0] == s[i] && s.compare(i, a.first.size(), a.first) == 0) { hit = &a; break; }
      if (hit || i == s.size()) {
        if (i > from) t->plain(s.substr(from, i - from), ids);
        if (!hit) break;
        ids.push_back(hit->second), i += hit->first.size(), from = i;
      } else ++i;
    }
  for (int i = 0; i < int(ids.size()) && i < cap; ++i) out[i] = ids[i];
  return int(ids.size());
}
const char* lfm_tok_bytes(const lfm_tokenizer* t, int32_t id, int* len) {
  if (id < 0 || size_t(id) >= t->bytes.size()) { *len = 0; return ""; }
  *len = int(t->bytes[id].size()); return t->bytes[id].data();
}
int lfm_tok_special(const lfm_tokenizer* t, int32_t id) { return id >= 0 && size_t(id) < t->special.size() && t->special[id]; }
