#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static inline double eval_a(int i, int j) {
  return 1.0 / (((i + j) * (i + j + 1)) / 2 + i + 1);
}

static void eval_au(int n, const double *u, double *v) {
  for (int i = 0; i < n; i++) {
    double t = 0.0;
    for (int j = 0; j < n; j++) t += eval_a(i, j) * u[j];
    v[i] = t;
  }
}

static void eval_atu(int n, const double *u, double *v) {
  for (int i = 0; i < n; i++) {
    double t = 0.0;
    for (int j = 0; j < n; j++) t += eval_a(j, i) * u[j];
    v[i] = t;
  }
}

static void eval_atau(int n, const double *u, double *v, double *w) {
  eval_au(n, u, w);
  eval_atu(n, w, v);
}

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 1000;
  double *u = (double *)malloc((size_t)n * sizeof(double));
  double *v = (double *)calloc((size_t)n, sizeof(double));
  double *w = (double *)calloc((size_t)n, sizeof(double));
  for (int i = 0; i < n; i++) u[i] = 1.0;

  for (int i = 0; i < 10; i++) {
    eval_atau(n, u, v, w);
    eval_atau(n, v, u, w);
  }

  double vBv = 0.0, vv = 0.0;
  for (int i = 0; i < n; i++) {
    vBv += u[i] * v[i];
    vv += v[i] * v[i];
  }
  printf("%.9f\n", sqrt(vBv / vv));
  free(u);
  free(v);
  free(w);
  return 0;
}
