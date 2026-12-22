#include "ViewSharpness.h"

#include <math.h>
#include <stddef.h>

#define SIDE 160

static double sample(const uint8_t *g, int w, int h, int stride, double x, double y) {
  x = fmin(fmax(x, 0), w - 1.001);
  y = fmin(fmax(y, 0), h - 1.001);
  const int xi = (int)x, yi = (int)y;
  const double a = x - xi, b = y - yi;
  const uint8_t *p = g + (ptrdiff_t)yi * stride + xi;
  return (1 - b) * ((1 - a) * p[0] + a * p[1]) + b * ((1 - a) * p[stride] + a * p[stride + 1]);
}

double rm_view_sharpness(const uint8_t *luma, int32_t width, int32_t height, int32_t stride, const double *box) {
  if (!luma || !box || width < 2 || height < 2 || stride < width) return 0;
  if (!(isfinite(box[0]) && isfinite(box[1]) && isfinite(box[2]) && isfinite(box[3]))) return 0;
  const double x0 = fmax(box[0], 0), y0 = fmax(box[1], 0), x1 = fmin(box[2], width), y1 = fmin(box[3], height);
  if (!(x1 - x0 >= 6 && y1 - y0 >= 6)) return 0;
  const double step = fmax(x1 - x0, y1 - y0) / SIDE;   // picture pixels per output pixel
  int w = (int)((x1 - x0) / step + .5), h = (int)((y1 - y0) / step + .5);
  if (w > SIDE) w = SIDE;
  if (h > SIDE) h = SIDE;
  if (w < 3 || h < 3) return 0;
  // Average k x k samples per output pixel when shrinking, so noise and fine grit do not count as sharpness.
  int k = (int)ceil(step);
  if (k > 8) k = 8;
  float row[3][SIDE];
  double sum = 0, sq = 0;
  int n = 0;
  for (int y = 0; y < h; y++) {
    float *out = row[y % 3];
    for (int x = 0; x < w; x++) {
      double v = 0;
      for (int j = 0; j < k; j++) {
        for (int i = 0; i < k; i++) {
          v += sample(luma, width, height, stride, x0 + (x + (i + .5) / k) * step - .5, y0 + (y + (j + .5) / k) * step - .5);
        }
      }
      out[x] = (float)(v / (k * k));
    }
    if (y < 2) continue;
    const float *a = row[(y - 2) % 3], *b = row[(y - 1) % 3], *c = out;
    for (int x = 1; x < w - 1; x++) {
      const double l = (double)a[x] + c[x] + b[x - 1] + b[x + 1] - 4.0 * b[x];
      sum += l;
      sq += l * l;
      n++;
    }
  }
  if (n == 0) return 0;
  const double mean = sum / n;
  return sq / n - mean * mean;
}
