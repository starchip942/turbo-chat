// convert TARGET.gguf DRAFT.gguf TOWER.gguf|- RECIPE_DIR OUT_DIR
#include "../Core/convert.h"
#include <cstdio>
#include <string>
int main(int, char** v) {
  char e[512] = ""; const std::string o = v[5]; const bool vis = v[3][0] != '-';
  const int r = lfm_convert(v[1], v[2], vis ? v[3] : nullptr, v[4], (o + "/target.bin").c_str(), (o + "/draft.bin").c_str(),
                            vis ? (o + "/tower.bin").c_str() : nullptr, [](double x, void*) { fprintf(stderr, "%.2f ", x); }, nullptr, e, 512);
  puts(e); return r;
}
