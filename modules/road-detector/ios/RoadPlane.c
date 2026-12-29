#include "RoadPlane.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// Points are kept as (a, b, d): two level directions and the distance below the camera.
typedef struct { double a, b, d, z; } P3;

static int cmp(const void *x, const void *y) {
  double a = *(const double *)x, b = *(const double *)y;
  return (a > b) - (a < b);
}

/// d = s·a + t·b + c, least squares over the points within `tol` of the plane given in `p` (all when tol <= 0).
static int fit(const P3 *q, int n, double tol, double p[3]) {
  double S[3][4] = {{0}};
  int m = 0;
  for (int i = 0; i < n; i++) {
    if (tol > 0 && fabs(q[i].d - p[0] * q[i].a - p[1] * q[i].b - p[2]) > tol) continue;
    double v[4] = {q[i].a, q[i].b, 1, q[i].d};
    for (int r = 0; r < 3; r++) for (int c = 0; c < 4; c++) S[r][c] += v[r] * v[c];
    m++;
  }
  if (m < 3) return 0;
  for (int k = 0; k < 3; k++) {
    int best = k;
    for (int r = k + 1; r < 3; r++) if (fabs(S[r][k]) > fabs(S[best][k])) best = r;
    if (fabs(S[best][k]) < 1e-9) return 0;
    if (best != k) for (int c = 0; c < 4; c++) { double x = S[k][c]; S[k][c] = S[best][c]; S[best][c] = x; }
    for (int r = 0; r < 3; r++) {
      if (r == k) continue;
      double f = S[r][k] / S[k][k];
      for (int c = k; c < 4; c++) S[r][c] -= f * S[k][c];
    }
  }
  for (int k = 0; k < 3; k++) p[k] = S[k][3] / S[k][k];
  return m;
}

int32_t rm_camera_height(const float *depth, int32_t width, int32_t height, int32_t stride, const uint8_t *conf,
                         int32_t conf_stride, double fx, double fy, double cx, double cy, const double *down,
                         RMRoadPlane *out) {
  if (!out) return RM_PLANE_BAD_INPUT;
  memset(out, 0, sizeof *out);
  out->issue = RM_PLANE_BAD_INPUT;
  if (!depth || !down || width < 16 || height < 16 || stride < width || (conf && conf_stride < width) || !(fx > 1) ||
      !(fy > 1)) return out->issue;
  double g[3] = {down[0], down[1], down[2]}, len = sqrt(g[0] * g[0] + g[1] * g[1] + g[2] * g[2]);
  if (!(len > 1e-6)) return out->issue;
  for (int i = 0; i < 3; i++) g[i] /= len;
  // Two directions square to gravity.
  double u[3], v[3], ref[3] = {fabs(g[0]) < .8, fabs(g[0]) >= .8, 0};
  double k = ref[0] * g[0] + ref[1] * g[1];
  for (int i = 0; i < 3; i++) u[i] = ref[i] - k * g[i];
  len = sqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]);
  for (int i = 0; i < 3; i++) u[i] /= len;
  v[0] = g[1] * u[2] - g[2] * u[1]; v[1] = g[2] * u[0] - g[0] * u[2]; v[2] = g[0] * u[1] - g[1] * u[0];

  int step = width > 400 ? 4 : 2, cap = (width / step + 1) * (height / step + 1), n = 0;
  P3 *q = malloc(sizeof(P3) * (size_t)cap);
  double *tmp = malloc(sizeof(double) * (size_t)cap);
  if (!q || !tmp) goto end;
  for (int y = 0; y < height; y += step)
    for (int x = 0; x < width; x += step) {
      double z = depth[y * stride + x];
      if (!(z >= .4 && z <= 5) || (conf && conf[y * conf_stride + x] < 1)) continue;
      double p[3] = {(x - cx) / fx * z, (y - cy) / fy * z, z}, d = p[0] * g[0] + p[1] * g[1] + p[2] * g[2];
      if (d < .3) continue;   // level with the camera or just below it: handlebar, screen, cars
      q[n++] = (P3){p[0] * u[0] + p[1] * u[1] + p[2] * u[2], p[0] * v[0] + p[1] * v[1] + p[2] * v[2], d, z};
    }
  out->points = n;
  out->issue = RM_PLANE_FEW_POINTS;
  if (n < 400) goto end;

  // Try planes through 3 readings, keep the nearly level one that holds the most.
  const double tol = .025, steep = tan(10 * M_PI / 180);
  double best[3] = {0, 0, 0};
  int most = 0;
  uint32_t seed = 12345;
  for (int it = 0; it < 400; it++) {
    P3 s[3];
    for (int i = 0; i < 3; i++) { seed = seed * 1664525u + 1013904223u; s[i] = q[(seed >> 8) % (uint32_t)n]; }
    double p[3] = {0, 0, 0};
    if (!fit(s, 3, 0, p) || hypot(p[0], p[1]) > steep) continue;
    int in = 0;
    for (int i = 0; i < n; i += 2) in += fabs(q[i].d - p[0] * q[i].a - p[1] * q[i].b - p[2]) < tol;
    if (in > most) { most = in; memcpy(best, p, sizeof best); }
  }
  out->issue = RM_PLANE_NOT_FOUND;
  if (most * 2 < 300) goto end;
  for (int i = 0; i < 4; i++) if (fit(q, n, tol, best) < 300) goto end;
  if (hypot(best[0], best[1]) > steep) goto end;

  int m = 0;
  double scatter = 0;
  for (int i = 0; i < n; i++) {
    double r = q[i].d - best[0] * q[i].a - best[1] * q[i].b - best[2];
    if (fabs(r) > tol) continue;
    scatter += r * r;
    tmp[m++] = q[i].z;
  }
  if (m < 300) goto end;
  qsort(tmp, (size_t)m, sizeof(double), cmp);
  double slant = sqrt(1 + best[0] * best[0] + best[1] * best[1]);
  out->height_m = best[2] / slant;
  out->slope_deg = atan(hypot(best[0], best[1])) * 180 / M_PI;
  out->share = (double)m / n;
  out->scatter_m = sqrt(scatter / m) / slant;
  out->near_m = tmp[m / 20];
  out->far_m = tmp[m - 1 - m / 20];
  out->issue = RM_PLANE_OK;

end:
  free(q);
  free(tmp);
  return out->issue;
}
