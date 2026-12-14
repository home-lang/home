#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 1600;
  double inv = 2.0 / (double)n;
  uint32_t hash = 2166136261u;

  for (int y = 0; y < n; y++) {
    double ci = y * inv - 1.0;
    uint32_t byte_acc = 0;
    int bit_num = 0;
    for (int x = 0; x < n; x++) {
      double cr = x * inv - 1.5;
      double zr = 0.0, zi = 0.0, tr = 0.0, ti = 0.0;
      int iter = 0;
      while (iter < 50 && tr + ti <= 4.0) {
        zi = 2.0 * zr * zi + ci;
        zr = tr - ti + cr;
        tr = zr * zr;
        ti = zi * zi;
        iter++;
      }
      byte_acc = (byte_acc << 1) | (tr + ti <= 4.0 ? 1u : 0u);
      bit_num++;
      if (bit_num == 8) {
        hash ^= byte_acc;
        hash *= 16777619u;
        byte_acc = 0;
        bit_num = 0;
      } else if (x == n - 1) {
        byte_acc <<= (8 - (n & 7));
        hash ^= byte_acc;
        hash *= 16777619u;
        byte_acc = 0;
        bit_num = 0;
      }
    }
  }
  printf("%d %08x\n", n, hash);
  return 0;
}
