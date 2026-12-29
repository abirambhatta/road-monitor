#include "RoadParallax.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// Steps: 1. pick sharp points on the road around the box, inside the box, and on plain road beside it;
// 2. follow them through the frames (Lucas-Kanade on image pyramids, checked backwards);
// 3. find the camera movement and the road's direction that explain the road points (one road, all frames);
// 4. with that movement known, solve each point's depth below the road from all frames together.

#define LEVELS 5
#define WIN 10            // half window: 21 x 21 pixels
#define MAXF 24
#define ROAD_X 26
#define ROAD_Y 18
#define HOLE_X 18
#define HOLE_Y 12
#define SIDE_X 10
#define SIDE_Y 8
#define MAXP (ROAD_X * ROAD_Y + HOLE_X * HOLE_Y + 2 * SIDE_X * SIDE_Y)
enum { ROAD = 0, HOLE = 1, LEFT = 2, RIGHT = 3 };

typedef struct { uint8_t *p[LEVELS]; int w[LEVELS], h[LEVELS], s[LEVELS]; } Pyr;
typedef struct { double x, y; int kind; } Pt;
typedef struct { double R[9], t[3]; } Pose;   // X_other = R X_ref + t, lengths in camera heights

static int cmp(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x > y) - (x < y);
}
/// Sorts v.
static double quantile(double *v, int n, double q) {
  if (n <= 0) return NAN;
  qsort(v, (size_t)n, sizeof(double), cmp);
  double k = q * (n - 1);
  int i = (int)k;
  return i + 1 < n ? v[i] + (k - i) * (v[i + 1] - v[i]) : v[n - 1];
}

// MARK: pyramids and tracking

static int build(Pyr *y, const uint8_t *img, int w, int h, int stride) {
  memset(y, 0, sizeof *y);
  y->p[0] = (uint8_t *)img; y->w[0] = w; y->h[0] = h; y->s[0] = stride;   // level 0 is the caller's picture, never written
  for (int l = 1; l < LEVELS; l++) {
    int pw = y->w[l - 1], ph = y->h[l - 1], ps = y->s[l - 1], nw = pw / 2, nh = ph / 2;
    uint8_t *d = malloc((size_t)(nw * nh));
    if (!d) return 0;
    const uint8_t *q = y->p[l - 1];
    static const int k[5] = {1, 4, 6, 4, 1};
    for (int j = 0; j < nh; j++)
      for (int i = 0; i < nw; i++) {
        int sum = 0;
        for (int b = -2; b <= 2; b++) {
          int yy = 2 * j + b; yy = yy < 0 ? 0 : yy >= ph ? ph - 1 : yy;
          const uint8_t *r = q + (size_t)yy * (size_t)ps;
          int row = 0;
          for (int a = -2; a <= 2; a++) {
            int xx = 2 * i + a; xx = xx < 0 ? 0 : xx >= pw ? pw - 1 : xx;
            row += k[a + 2] * r[xx];
          }
          sum += k[b + 2] * row;
        }
        d[j * nw + i] = (uint8_t)((sum + 128) >> 8);
      }
    y->p[l] = d; y->w[l] = nw; y->h[l] = nh; y->s[l] = nw;
  }
  return 1;
}
static void drop(Pyr *y) { for (int l = 1; l < LEVELS; l++) free(y->p[l]); }

static inline float at(const Pyr *p, int l, float x, float y) {
  int i = (int)x, j = (int)y;
  float a = x - i, b = y - j;
  const uint8_t *r = p->p[l] + (size_t)j * (size_t)p->s[l] + i, *q = r + p->s[l];
  return (1 - b) * ((1 - a) * r[0] + a * r[1]) + b * ((1 - a) * q[0] + a * q[1]);
}

/// Follows one point from picture A to picture B. (x, y) starts as the guess and ends as the answer.
static int follow(const Pyr *A, const Pyr *B, double ax, double ay, double *x, double *y) {
  enum { S = 2 * WIN + 1 };
  float I[S * S], gx[S * S], gy[S * S];
  double dx = *x - ax, dy = *y - ay;   // movement at full size
  int solved = 0;
  for (int l = LEVELS - 1; l >= 0; l--) {
    double k = 1.0 / (1 << l);
    float px = (float)((ax + .5) * k - .5), py = (float)((ay + .5) * k - .5);
    int w = A->w[l], h = A->h[l];
    if (px < WIN + 2 || py < WIN + 2 || px > w - WIN - 4 || py > h - WIN - 4) continue;   // small levels near the edge
    double a = 0, b = 0, c = 0;
    for (int j = -WIN, n = 0; j <= WIN; j++)
      for (int i = -WIN; i <= WIN; i++, n++) {
        float u = px + i, v = py + j;
        I[n] = at(A, l, u, v);
        gx[n] = .5f * (at(A, l, u + 1, v) - at(A, l, u - 1, v));
        gy[n] = .5f * (at(A, l, u, v + 1) - at(A, l, u, v - 1));
        a += gx[n] * gx[n]; b += gx[n] * gy[n]; c += gy[n] * gy[n];
      }
    double det = a * c - b * b, low = .5 * (a + c - sqrt((a - c) * (a - c) + 4 * b * b));
    if (low < 2.0 * S * S / 100.0 || det <= 0) { if (l == 0) return 0; continue; }
    int inside = 1;
    for (int it = 0; it < 25; it++) {
      float qx = px + (float)(dx * k), qy = py + (float)(dy * k);
      if (!(qx > WIN + 1 && qy > WIN + 1 && qx < w - WIN - 3 && qy < h - WIN - 3)) { inside = 0; break; }
      double e = 0, f = 0, mean = 0;
      float D[S * S];
      for (int j = -WIN, n = 0; j <= WIN; j++)
        for (int i = -WIN; i <= WIN; i++, n++) { D[n] = I[n] - at(B, l, qx + i, qy + j); mean += D[n]; }
      mean /= S * S;   // brightness change (auto exposure, passing shadow)
      for (int n = 0; n < S * S; n++) { double d = D[n] - mean; e += d * gx[n]; f += d * gy[n]; }
      double ux = (c * e - b * f) / det, uy = (a * f - b * e) / det;
      dx += ux / k; dy += uy / k;
      if (ux * ux + uy * uy < 1e-4) break;
    }
    if (l == 0) { if (!inside) return 0; solved = 1; }
  }
  *x = ax + dx; *y = ay + dy;
  return solved;
}

/// The sharpest spot of a cell (largest "corner" value on the half-size picture). 0 when the cell has no texture.
static int corner(const Pyr *P, double x0, double y0, double x1, double y1, double *ox, double *oy) {
  const int l = 1, w = P->w[1], h = P->h[1], s = P->s[1], r = 3;
  int i0 = (int)(x0 / 2), i1 = (int)(x1 / 2), j0 = (int)(y0 / 2), j1 = (int)(y1 / 2);
  if (i0 < r + 1) i0 = r + 1;
  if (j0 < r + 1) j0 = r + 1;
  if (i1 > w - r - 2) i1 = w - r - 2;
  if (j1 > h - r - 2) j1 = h - r - 2;
  double best = 0;
  int si = (i1 - i0) / 8 + 1, sj = (j1 - j0) / 8 + 1;
  for (int j = j0; j <= j1; j += sj)
    for (int i = i0; i <= i1; i += si) {
      double a = 0, b = 0, c = 0;
      for (int v = -r; v <= r; v++) {
        const uint8_t *q = P->p[l] + (size_t)(j + v) * (size_t)s + i;
        for (int u = -r; u <= r; u++) {
          double gx = q[u + 1] - q[u - 1], gy = q[u + s] - q[u - s];
          a += gx * gx; b += gx * gy; c += gy * gy;
        }
      }
      double m = .5 * (a + c - sqrt((a - c) * (a - c) + 4 * b * b));
      if (m > best) { best = m; *ox = 2 * i + .5; *oy = 2 * j + .5; }
    }
  return best > 300;
}

// MARK: small matrix helpers

static void mul3(const double *A, const double *B, double *C) {
  double T[9];
  for (int i = 0; i < 3; i++)
    for (int j = 0; j < 3; j++) T[3 * i + j] = A[3 * i] * B[j] + A[3 * i + 1] * B[3 + j] + A[3 * i + 2] * B[6 + j];
  memcpy(C, T, sizeof T);
}
static void apply3(const double *A, const double *v, double *o) {
  double x = v[0], y = v[1], z = v[2];
  for (int i = 0; i < 3; i++) o[i] = A[3 * i] * x + A[3 * i + 1] * y + A[3 * i + 2] * z;
}
static double dot3(const double *a, const double *b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }
static void unit3(double *a) { double n = sqrt(dot3(a, a)); if (n > 1e-12) { a[0] /= n; a[1] /= n; a[2] /= n; } }
static void turn(const double *w, double *R) {   // rotation vector to matrix
  double a = sqrt(dot3(w, w)), c = cos(a), s = a < 1e-9 ? 1 : sin(a) / a, d = a < 1e-9 ? .5 : (1 - c) / (a * a);
  double x = w[0], y = w[1], z = w[2];
  double M[9] = {c + d * x * x, d * x * y - s * z, d * x * z + s * y, d * x * y + s * z, c + d * y * y, d * y * z - s * x,
                 d * x * z - s * y, d * y * z + s * x, c + d * z * z};
  memcpy(R, M, sizeof M);
}
/// Solves A x = b (n x n, row by row, destroyed) with row swaps. 0 when singular.
static int solve(double *A, double *b, int n) {
  for (int c = 0; c < n; c++) {
    int p = c;
    for (int r = c + 1; r < n; r++) if (fabs(A[r * n + c]) > fabs(A[p * n + c])) p = r;
    if (fabs(A[p * n + c]) < 1e-14) return 0;
    if (p != c) {
      for (int k = c; k < n; k++) { double t = A[c * n + k]; A[c * n + k] = A[p * n + k]; A[p * n + k] = t; }
      double t = b[c]; b[c] = b[p]; b[p] = t;
    }
    for (int r = c + 1; r < n; r++) {
      double f = A[r * n + c] / A[c * n + c];
      if (f == 0) continue;
      for (int k = c; k < n; k++) A[r * n + k] -= f * A[c * n + k];
      b[r] -= f * b[c];
    }
  }
  for (int r = n - 1; r >= 0; r--) {
    for (int k = r + 1; k < n; k++) b[r] -= A[r * n + k] * b[k];
    b[r] /= A[r * n + r];
  }
  return 1;
}

// MARK: camera movement from the road

/// Homography (normalised image coordinates) from point pairs by least squares with h33 = 1. 0 when degenerate.
static int homography(const double (*a)[2], const double (*b)[2], const int *idx, int n, double *H) {
  double M[64] = {0}, v[8] = {0};
  for (int q = 0; q < n; q++) {
    int i = idx ? idx[q] : q;
    double x = a[i][0], y = a[i][1], u = b[i][0], w = b[i][1];
    double r1[8] = {x, y, 1, 0, 0, 0, -u * x, -u * y}, r2[8] = {0, 0, 0, x, y, 1, -w * x, -w * y};
    for (int j = 0; j < 8; j++) {
      for (int k = 0; k < 8; k++) M[8 * j + k] += r1[j] * r1[k] + r2[j] * r2[k];
      v[j] += r1[j] * u + r2[j] * w;
    }
  }
  if (!solve(M, v, 8)) return 0;
  memcpy(H, v, 8 * sizeof(double));
  H[8] = 1;
  return 1;
}
static double herr(const double *H, const double *a, const double *b) {
  double z = H[6] * a[0] + H[7] * a[1] + H[8];
  double u = (H[0] * a[0] + H[1] * a[1] + H[2]) / z - b[0], v = (H[3] * a[0] + H[4] * a[1] + H[5]) / z - b[1];
  return u * u + v * v;
}
/// Fixed random seed: same input, same answer. Returns the number of points that fit; marks them in `in`.
static int ransac(const double (*a)[2], const double (*b)[2], int n, double tol, double *H, uint8_t *in) {
  uint64_t seed = 0x9E3779B97F4A7C15ull;
  int best = 0, idx[MAXP];
  double T[9];
  if (n < 12) return 0;
  for (int it = 0; it < 300; it++) {
    int s[4];
    for (int k = 0; k < 4; k++) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; s[k] = (int)(seed % (uint64_t)n); }
    if (s[0] == s[1] || s[0] == s[2] || s[0] == s[3] || s[1] == s[2] || s[1] == s[3] || s[2] == s[3]) continue;
    if (!homography(a, b, s, 4, T)) continue;
    int c = 0;
    for (int i = 0; i < n; i++) c += herr(T, a[i], b[i]) < tol * tol;
    if (c > best) { best = c; memcpy(H, T, sizeof T); }
  }
  for (int r = 0; r < 3 && best >= 12; r++) {
    int m = 0;
    for (int i = 0; i < n; i++) if (herr(H, a[i], b[i]) < tol * tol) idx[m++] = i;
    if (m < 12 || !homography(a, b, idx, m, H)) return 0;
    best = m;
  }
  for (int i = 0; i < n; i++) in[i] = herr(H, a[i], b[i]) < tol * tol;
  return best;
}

/// Middle singular value of H (from the eigenvalues of HᵀH), which sets H = R + t nᵀ to the right size.
static double middle(const double *H) {
  double A[9];
  for (int i = 0; i < 3; i++)
    for (int j = 0; j < 3; j++) A[3 * i + j] = H[i] * H[j] + H[3 + i] * H[3 + j] + H[6 + i] * H[6 + j];
  double q = (A[0] + A[4] + A[8]) / 3, p1 = A[1] * A[1] + A[2] * A[2] + A[5] * A[5];
  double p2 = (A[0] - q) * (A[0] - q) + (A[4] - q) * (A[4] - q) + (A[8] - q) * (A[8] - q) + 2 * p1, p = sqrt(p2 / 6);
  if (p < 1e-12) return sqrt(q);
  double B[9];
  for (int i = 0; i < 9; i++) B[i] = (A[i] - (i % 4 == 0 ? q : 0)) / p;
  double r = .5 * (B[0] * (B[4] * B[8] - B[5] * B[7]) - B[1] * (B[3] * B[8] - B[5] * B[6]) + B[2] * (B[3] * B[7] - B[4] * B[6]));
  double phi = acos(r < -1 ? -1 : r > 1 ? 1 : r) / 3;
  double e1 = q + 2 * p * cos(phi), e3 = q + 2 * p * cos(phi + 2 * M_PI / 3);
  return sqrt(3 * q - e1 - e3);
}

/// Where a road-plane point lifted `below` camera heights under the road lands in another frame, and (optional) how
/// it moves with `below`. ray = (x, y, 1) in the reference frame.
static int project(const Pose *P, const double *n, const double *ray, double below, double *u, double *du) {
  double down = dot3(n, ray), r[3];
  if (down < 1e-3) return 0;
  apply3(P->R, ray, r);
  double Z = (1 + below) / down, X = r[0] * Z + P->t[0], Y = r[1] * Z + P->t[1], W = r[2] * Z + P->t[2];
  if (W < 1e-3) return 0;
  u[0] = X / W; u[1] = Y / W;
  if (du) { double k = 1 / (down * W); du[0] = k * (r[0] - u[0] * r[2]); du[1] = k * (r[1] - u[1] * r[2]); }
  return 1;
}

/// Refines all camera movements and the one road direction together (Gauss-Newton, outliers weighted down).
static int adjust(Pose *P, int nf, double *n, int np, const double (*ray)[3], const uint8_t *use,
                  const double *obs, const uint8_t *seen, double tol) {
  int N = 6 * nf + 2;
  double *A = malloc(sizeof(double) * (size_t)(N * N)), *b = malloc(sizeof(double) * (size_t)N);
  if (!A || !b) { free(A); free(b); return 0; }
  int ok = 1;
  for (int it = 0; it < 12 && ok; it++) {
    memset(A, 0, sizeof(double) * (size_t)(N * N)); memset(b, 0, sizeof(double) * (size_t)N);
    // Two directions at right angles to n, in which it can turn.
    double e1[3] = {1 - n[0] * n[0], -n[0] * n[1], -n[0] * n[2]}, e2[3];
    unit3(e1);
    e2[0] = n[1] * e1[2] - n[2] * e1[1]; e2[1] = n[2] * e1[0] - n[0] * e1[2]; e2[2] = n[0] * e1[1] - n[1] * e1[0];
    for (int f = 0; f < nf; f++)
      for (int i = 0; i < np; i++) {
        if (!use[i] || !seen[f * MAXP + i]) continue;
        double down = dot3(n, ray[i]), r[3];
        if (down < 1e-3) continue;
        apply3(P[f].R, ray[i], r);
        double Z = 1 / down, q[3] = {r[0] * Z, r[1] * Z, r[2] * Z};
        double X[3] = {q[0] + P[f].t[0], q[1] + P[f].t[1], q[2] + P[f].t[2]};
        if (X[2] < 1e-3) continue;
        double u = X[0] / X[2], v = X[1] / X[2], k = 1 / X[2];
        double ru = obs[2 * (f * MAXP + i)] - u, rv = obs[2 * (f * MAXP + i) + 1] - v;
        double w = 1 / (1 + (ru * ru + rv * rv) / (tol * tol));
        w *= w;
        double dz1 = -Z * dot3(e1, ray[i]) / down, dz2 = -Z * dot3(e2, ray[i]) / down;
        // dX for: turn about x, y, z (left-multiplied), shift x, y, z, road direction e1, e2
        double D[8][3] = {{0, -q[2], q[1]}, {q[2], 0, -q[0]}, {-q[1], q[0], 0}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1},
                          {r[0] * dz1, r[1] * dz1, r[2] * dz1}, {r[0] * dz2, r[1] * dz2, r[2] * dz2}};
        double Ju[8], Jv[8];
        int id[8];
        for (int c = 0; c < 8; c++) {
          Ju[c] = k * (D[c][0] - u * D[c][2]); Jv[c] = k * (D[c][1] - v * D[c][2]);
          id[c] = c < 6 ? 6 * f + c : 6 * nf + c - 6;
        }
        for (int c = 0; c < 8; c++) {
          b[id[c]] += w * (Ju[c] * ru + Jv[c] * rv);
          for (int d = 0; d < 8; d++) A[id[c] * N + id[d]] += w * (Ju[c] * Ju[d] + Jv[c] * Jv[d]);
        }
      }
    for (int c = 0; c < N; c++) A[c * N + c] *= 1 + 1e-6;
    ok = solve(A, b, N);
    if (!ok) break;
    double step = 0;
    for (int f = 0; f < nf; f++) {
      double T[9];
      turn(b + 6 * f, T);
      mul3(T, P[f].R, P[f].R);
      for (int c = 0; c < 3; c++) P[f].t[c] += b[6 * f + 3 + c];
      for (int c = 0; c < 6; c++) step = fmax(step, fabs(b[6 * f + c]));
    }
    for (int c = 0; c < 3; c++) n[c] += b[6 * nf] * e1[c] + b[6 * nf + 1] * e2[c];
    unit3(n);
    if (!isfinite(step) || step > 10) ok = 0;
    if (step < 1e-8) break;
  }
  free(A); free(b);
  return ok;
}

/// Depth below the road of one point from the frames f0..<f1. 0 when they do not agree or see it.
static int pointDepth(const Pose *P, int f0, int f1, const double *n, const double *ray, const double *obs,
                      const uint8_t *seen, int i, double tol, double *out) {
  double h = 0;
  for (int it = 0; it < 10; it++) {
    double a = 0, b = 0;
    for (int f = f0; f < f1; f++) {
      double u[2], d[2];
      if (!seen[f * MAXP + i] || !project(&P[f], n, ray, h, u, d)) continue;
      double x = obs[2 * (f * MAXP + i)] - u[0], y = obs[2 * (f * MAXP + i) + 1] - u[1];
      double w = 1 / (1 + (x * x + y * y) / (tol * tol));
      a += w * (d[0] * d[0] + d[1] * d[1]); b += w * (d[0] * x + d[1] * y);
    }
    if (a < 1e-10) return 0;
    double s = b / a;
    s = s > .1 ? .1 : s < -.1 ? -.1 : s;
    h += s;
    if (fabs(s) < 1e-6) break;
  }
  int good = 0, all = 0;
  for (int f = f0; f < f1; f++) {
    double u[2];
    if (!seen[f * MAXP + i] || !project(&P[f], n, ray, h, u, NULL)) continue;
    double x = obs[2 * (f * MAXP + i)] - u[0], y = obs[2 * (f * MAXP + i) + 1] - u[1];
    all++; good += x * x + y * y < 4 * tol * tol;
  }
  if (all == 0 || 2 * good < all + 1 || fabs(h) > .5) return 0;
  *out = h;
  return 1;
}

int32_t rm_pothole_depth(const uint8_t *const *frames, int32_t count, int32_t ref, int32_t width, int32_t height,
                         int32_t stride, double fx, double fy, double cx, double cy, const double *down,
                         const double *box, RMDepth *out) {
  if (!out) return RM_BAD_INPUT;
  memset(out, 0, sizeof *out);
  out->beside_left = out->beside_right = NAN;
  out->baseline_frame = -1;
  out->issue = RM_BAD_INPUT;
  if (!frames || !down || !box || count < 2 || count > MAXF || ref < 0 || ref >= count || width < 320 || height < 180 ||
      stride < width || !(fx > 1) || !(fy > 1)) return out->issue;
  double x0 = box[0], y0 = box[1], x1 = box[2], y1 = box[3], bw = x1 - x0, bh = y1 - y0;
  if (!(bw >= 16) || !(bh >= 10)) return out->issue;

  Pyr *pyr = calloc((size_t)count, sizeof(Pyr));
  double *obs = calloc((size_t)(MAXF * MAXP * 2), sizeof(double));
  uint8_t *seen = calloc((size_t)(MAXF * MAXP), 1);
  int built = 0, fine = pyr && obs && seen;
  for (; fine && built < count; built++) fine = build(&pyr[built], frames[built], width, height, stride);
  if (!fine) goto end;

  // 1. Points. The road band is wide enough to fix the camera movement and close enough to be one flat surface.
  Pt pt[MAXP];
  int np = 0;
  {
    double px = fmax(bw, width / 12.0), py = fmax(.9 * bh, height / 13.0), m = WIN + 4;
    double X0 = fmax(x0 - px, m), X1 = fmin(x1 + px, width - m), Y0 = fmax(y0 - py, m), Y1 = fmin(y1 + py, height - m);
    double cxB = (x0 + x1) / 2, cyB = (y0 + y1) / 2;
    for (int k = 0; k < 4; k++) {
      int nx = k == ROAD ? ROAD_X : k == HOLE ? HOLE_X : SIDE_X, ny = k == ROAD ? ROAD_Y : k == HOLE ? HOLE_Y : SIDE_Y;
      double mid = k == LEFT ? cxB - .95 * bw : k == RIGHT ? cxB + .95 * bw : cxB, rx = .36 * bw, ry = .36 * bh;
      double ax = k == ROAD ? X0 : mid - rx, bx = k == ROAD ? X1 : mid + rx;
      double ay = k == ROAD ? Y0 : cyB - ry, by = k == ROAD ? Y1 : cyB + ry;
      if (k >= LEFT && (ax < m || bx > width - m)) continue;
      double dx = (bx - ax) / nx, dy = (by - ay) / ny;
      for (int j = 0; j < ny; j++)
        for (int i = 0; i < nx; i++) {
          double u = 0, v = 0;
          if (!corner(&pyr[ref], ax + i * dx, ay + j * dy, ax + (i + 1) * dx, ay + (j + 1) * dy, &u, &v)) continue;
          if (u < m || v < m || u > width - m || v > height - m) continue;
          if (k == ROAD) {
            if (u > x0 - .08 * bw && u < x1 + .08 * bw && v > y0 - .12 * bh && v < y1 + .12 * bh) continue;
          } else if ((u - mid) * (u - mid) / (rx * rx) + (v - cyB) * (v - cyB) / (ry * ry) > 1) continue;
          pt[np].x = u; pt[np].y = v; pt[np++].kind = k;
        }
    }
  }

  // 2. Follow the points away from the reference frame, in both directions. A point is lost once the way back does
  // not return to where it came from.
  for (int dir = -1; dir <= 1; dir += 2) {
    double cur[MAXP][2];
    uint8_t live[MAXP];
    double vx[MAXP], vy[MAXP];
    for (int i = 0; i < np; i++) { cur[i][0] = pt[i].x; cur[i][1] = pt[i].y; live[i] = 1; vx[i] = vy[i] = 0; }
    for (int f = ref + dir; f >= 0 && f < count; f += dir) {
      const Pyr *A = &pyr[f - dir], *B = &pyr[f];
      int left = 0;
      for (int i = 0; i < np; i++) {
        if (!live[i]) continue;
        double x = cur[i][0] + vx[i], y = cur[i][1] + vy[i], bx = cur[i][0], by = cur[i][1];
        live[i] = 0;
        if (!follow(A, B, cur[i][0], cur[i][1], &x, &y)) {
          x = cur[i][0]; y = cur[i][1];   // the last movement was a bad guess: try again from no movement
          if (!follow(A, B, cur[i][0], cur[i][1], &x, &y)) continue;
        }
        if (!follow(B, A, x, y, &bx, &by) || hypot(bx - cur[i][0], by - cur[i][1]) > .7) continue;
        vx[i] = x - cur[i][0]; vy[i] = y - cur[i][1];
        cur[i][0] = x; cur[i][1] = y;
        live[i] = 1; left++;
        seen[f * MAXP + i] = 1;
        obs[2 * (f * MAXP + i)] = (x - cx) / fx; obs[2 * (f * MAXP + i) + 1] = (y - cy) / fy;
      }
      if (left < 40) break;
    }
  }

  // 3. Camera movement: first each frame on its own, then all together with one road direction.
  double ray[MAXP][3], n[3] = {down[0], down[1], down[2]}, tol = 1.5 / fx;
  unit3(n);
  for (int i = 0; i < np; i++) { ray[i][0] = (pt[i].x - cx) / fx; ray[i][1] = (pt[i].y - cy) / fy; ray[i][2] = 1; }
  Pose pose[MAXF];
  int nf = 0, from[MAXF];
  uint8_t fit[MAXP], use[MAXP];
  int votes[MAXP] = {0}, tries[MAXP] = {0}, tracked = 0;
  double flat = 0;
  for (int f = 0; f < count; f++) {
    if (f == ref) continue;
    double a[MAXP][2], b[MAXP][2], H[9];
    int id[MAXP], m = 0;
    for (int i = 0; i < np; i++)
      if (pt[i].kind == ROAD && seen[f * MAXP + i]) {
        a[m][0] = ray[i][0]; a[m][1] = ray[i][1];
        b[m][0] = obs[2 * (f * MAXP + i)]; b[m][1] = obs[2 * (f * MAXP + i) + 1];
        id[m++] = i;
      }
    if (m < 50) continue;
    tracked++;
    int k = ransac((const double(*)[2])a, (const double(*)[2])b, m, tol, H, fit);
    flat += (double)k / m;
    if (k < 35 || k < .35 * m) continue;
    double s = middle(H);
    if (!(s > 1e-6)) continue;
    double z = H[6] * a[0][0] + H[7] * a[0][1] + H[8];
    if (z < 0) s = -s;
    // H = R + t nᵀ with R close to "no turn": a start for the joint fit.
    Pose q = {{1, 0, 0, 0, 1, 0, 0, 0, 1}, {0, 0, 0}};
    for (int r = 0; r < 3; r++)
      for (int c = 0; c < 3; c++) q.t[r] += (H[3 * r + c] / s - (r == c)) * n[c];
    for (int j = 0; j < m; j++) { tries[id[j]]++; votes[id[j]] += fit[j]; }
    // Pack the frames that are used at the front.
    if (nf != f) {
      memcpy(obs + (size_t)(2 * nf * MAXP), obs + (size_t)(2 * f * MAXP), sizeof(double) * 2 * MAXP);
      memcpy(seen + (size_t)(nf * MAXP), seen + (size_t)(f * MAXP), MAXP);
    }
    from[nf] = f;
    pose[nf++] = q;
  }
  if (tracked < 2) { out->issue = RM_FEW_ROAD_POINTS; goto end; }
  if (nf < 2) { out->issue = RM_ROAD_NOT_FLAT; goto end; }
  for (int i = 0; i < np; i++) {
    use[i] = pt[i].kind == ROAD && tries[i] > 0 && votes[i] * 3 >= tries[i] * 2;
    out->road_points += use[i];
  }
  out->frames_used = nf;
  if (out->road_points < 35) { out->issue = RM_FEW_ROAD_POINTS; goto end; }
  if (!adjust(pose, nf, n, np, (const double(*)[3])ray, use, obs, seen, tol)) { out->issue = RM_ROAD_NOT_FLAT; goto end; }
  memcpy(out->normal, n, sizeof n);
  for (int f = 0; f < nf; f++) {
    double moved = sqrt(dot3(pose[f].t, pose[f].t));
    if (moved > out->baseline) { out->baseline = moved; out->baseline_frame = from[f]; }
  }
  if (out->baseline < .12) { out->issue = RM_NOT_ENOUGH_MOTION; goto end; }

  // 4. Depth of every point, from all frames.
  {
    double v[MAXP], h;
    int m = 0, sides = 0;
    // All followed road points, not only the ones the fit kept: this is the honest noise of plain road.
    for (int i = 0; i < np; i++)
      if (pt[i].kind == ROAD && pointDepth(pose, 0, nf, n, ray[i], obs, seen, i, tol, &h)) v[m++] = h;
    out->road_scatter = quantile(v, m, .75) - quantile(v, m, .25);
    for (int k = LEFT; k <= RIGHT; k++) {
      m = 0;
      for (int i = 0; i < np; i++)
        if (pt[i].kind == k && pointDepth(pose, 0, nf, n, ray[i], obs, seen, i, tol, &h)) v[m++] = h;
      double med = m >= 12 ? quantile(v, m, .5) : NAN;
      if (k == LEFT) out->beside_left = med; else out->beside_right = med;
      sides += m >= 12;
    }
    (void)sides;
    m = 0;
    for (int i = 0; i < np; i++)
      if (pt[i].kind == HOLE && pointDepth(pose, 0, nf, n, ray[i], obs, seen, i, tol, &h)) v[m++] = h;
    out->hole_points = m;
    if (m < 15) { out->issue = RM_FEW_HOLE_POINTS; goto end; }
    out->depth_median = quantile(v, m, .5);
    out->depth_p90 = quantile(v, m, .9);
    // Each frame alone (when the camera moved far enough by then): do they tell the same story?
    double one[MAXF];
    int c = 0;
    for (int f = 0; f < nf; f++) {
      if (sqrt(dot3(pose[f].t, pose[f].t)) < .1) continue;
      m = 0;
      for (int i = 0; i < np; i++)
        if (pt[i].kind == HOLE && pointDepth(pose, f, f + 1, n, ray[i], obs, seen, i, tol, &h)) v[m++] = h;
      if (m >= 12) one[c++] = quantile(v, m, .5);
    }
    if (c < 2) { out->issue = RM_NOT_ENOUGH_MOTION; goto end; }
    out->depth_low = quantile(one, c, .25);
    out->depth_high = quantile(one, c, .75);
    out->issue = !(out->road_scatter <= .06) ? RM_ROAD_NOT_FLAT : out->depth_high - out->depth_low > .025 ? RM_UNSTEADY : RM_OK;
  }

end:
  if (pyr) for (int i = 0; i < built; i++) drop(&pyr[i]);
  free(pyr); free(obs); free(seen);
  return out->issue;
}
