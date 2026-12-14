/**
 * A4 sheet check: measures a sheet of A4 paper (29.7 × 21.0 cm) lying on the road in one camera frame, using the
 * vehicle's tape-measured camera height, the phone's gravity reading and the camera's focal length, and compares
 * the result with the real size.
 *
 * Model: pinhole camera, flat road. Camera axes: x right, y down, z forward (the frame as the sensor gives it,
 * landscape). For the iPhone back camera that frame is upright with the phone held landscape, top to the left,
 * so camera x = −device y, camera y = −device x, camera z = −device z. Gravity in camera axes is then the road's
 * downward normal. A pixel's ray d hits the road at t·d with t = h / (g·d). Sizes on the road scale with h, so
 * true/measured gives a corrected height that absorbs height, focal-length and crop errors together.
 * Not validated on the phone yet.
 */

export const A4_LONG_CM = 29.7;
export const A4_SHORT_CM = 21.0;

export type Intrinsics = { fx: number; fy: number; cx: number; cy: number };
export type Point = { x: number; y: number };
export type Vec3 = [number, number, number];

export type A4Input = {
  /** Frame size in pixels. */
  width: number;
  height: number;
  /** Gravity in device axes (g). */
  gravity: Vec3;
  /** Horizontal field of view (degrees), used when no intrinsics. */
  fovDeg: number;
  intrinsics?: Intrinsics;
  /** Camera lens height above the road (cm). */
  heightCm: number;
  /** Added to the tilt from gravity (degrees, + = camera looks further down). Default 0. */
  tiltOffsetDeg?: number;
};

export type A4Result = {
  longCm: number;
  shortCm: number;
  longErrPct: number;
  shortErrPct: number;
  /** Mean of the two diagonals, against the true 36.4 cm. */
  diagonalCm: number;
  /** Ground distance from the point under the camera to the sheet's centre (m). */
  distanceM: number;
  /** Height that would make the sheet measure its true size (cm). */
  suggestedHeightCm: number;
  /** Spread (1 s.d., %) of the size from ±2 px corner placement error, by simulation. */
  tapSpreadPct: number;
  focalSource: 'intrinsics' | 'field of view';
};

/** Gravity in camera axes, unit length (points down to the road); `tiltOffsetDeg` turns the camera further down. */
export function gravityInCamera(g: Vec3, tiltOffsetDeg = 0): Vec3 {
  const c: Vec3 = [-g[1], -g[0], -g[2]];
  const n = Math.hypot(c[0], c[1], c[2]) || 1;
  const [x, y, z] = [c[0] / n, c[1] / n, c[2] / n];
  const a = (tiltOffsetDeg * Math.PI) / 180;
  return [x, y * Math.cos(a) - z * Math.sin(a), z * Math.cos(a) + y * Math.sin(a)];
}

/** Intrinsics from the camera if they look sane for this frame, otherwise from the field of view. */
export function cameraMatrix(input: Pick<A4Input, 'width' | 'height' | 'fovDeg' | 'intrinsics'>): {
  k: Intrinsics;
  source: A4Result['focalSource'];
} {
  const { width: w, height: h, intrinsics: k } = input;
  if (
    k &&
    k.fx > 0.4 * w &&
    k.fx < 4 * w &&
    Math.abs(k.fy / k.fx - 1) < 0.1 &&
    Math.abs(k.cx - w / 2) < 0.15 * w &&
    Math.abs(k.cy - h / 2) < 0.15 * h
  ) {
    return { k, source: 'intrinsics' };
  }
  const f = w / 2 / Math.tan(((input.fovDeg || 70) * Math.PI) / 360);
  return { k: { fx: f, fy: f, cx: w / 2, cy: h / 2 }, source: 'field of view' };
}

/** Where a frame pixel lies on the road (camera-centred, metres along the camera axes); null above the horizon. */
export function onRoad(p: Point, k: Intrinsics, g: Vec3, heightM: number): Vec3 | null {
  const d: Vec3 = [(p.x - k.cx) / k.fx, (p.y - k.cy) / k.fy, 1];
  const down = g[0] * d[0] + g[1] * d[1] + g[2] * d[2];
  if (down <= 1e-6) return null;
  const t = heightM / down;
  return [d[0] * t, d[1] * t, d[2] * t];
}

const dist = (a: Vec3, b: Vec3) => Math.hypot(a[0] - b[0], a[1] - b[1], a[2] - b[2]);

/** Corners in order around the sheet (by angle about their centre), whatever order they were tapped in. */
export function orderCorners(c: Point[]): Point[] {
  const mx = c.reduce((s, p) => s + p.x, 0) / c.length;
  const my = c.reduce((s, p) => s + p.y, 0) / c.length;
  return [...c].sort((a, b) => Math.atan2(a.y - my, a.x - mx) - Math.atan2(b.y - my, b.x - mx));
}

/** Long side, short side and diagonal (cm) of a quadrilateral of 4 frame pixels, or null if a corner is off the road. */
function sides(corners: Point[], k: Intrinsics, g: Vec3, hM: number) {
  const q = orderCorners(corners).map((p) => onRoad(p, k, g, hM));
  if (q.some((p) => p == null)) return null;
  const [a, b, c, d] = q as Vec3[];
  const p1 = (dist(a, b) + dist(c, d)) / 2;
  const p2 = (dist(b, c) + dist(d, a)) / 2;
  const centre: Vec3 = [(a[0] + b[0] + c[0] + d[0]) / 4, (a[1] + b[1] + c[1] + d[1]) / 4, (a[2] + b[2] + c[2] + d[2]) / 4];
  // Horizontal distance: remove the height along gravity.
  const along = centre[0] * g[0] + centre[1] * g[1] + centre[2] * g[2];
  const flat = Math.sqrt(Math.max(0, centre[0] ** 2 + centre[1] ** 2 + centre[2] ** 2 - along ** 2));
  return {
    longCm: Math.max(p1, p2) * 100,
    shortCm: Math.min(p1, p2) * 100,
    diagonalCm: ((dist(a, c) + dist(b, d)) / 2) * 100,
    distanceM: flat,
  };
}

/** Small deterministic random numbers (normal), so the spread is the same each time for the same taps. */
function gaussians(n: number, seed = 1): number[] {
  let s = seed;
  const u = () => {
    s = (s * 1103515245 + 12345) % 2147483648;
    return (s + 1) / 2147483649;
  };
  const out: number[] = [];
  while (out.length < n) {
    const r = Math.sqrt(-2 * Math.log(u()));
    const a = 2 * Math.PI * u();
    out.push(r * Math.cos(a), r * Math.sin(a));
  }
  return out;
}

/** Measures the sheet from its 4 corners (frame pixels). Null if a corner is above the horizon. */
export function measureA4(corners: Point[], input: A4Input): A4Result | null {
  if (corners.length !== 4 || !(input.heightCm > 0)) return null;
  const { k, source } = cameraMatrix(input);
  const g = gravityInCamera(input.gravity, input.tiltOffsetDeg ?? 0);
  const hM = input.heightCm / 100;
  const m = sides(corners, k, g, hM);
  if (!m) return null;
  const scale = (A4_LONG_CM + A4_SHORT_CM) / (m.longCm + m.shortCm);
  // Corner placement error: each corner moved by a normal 2 px in x and y, 200 times.
  const z = gaussians(200 * 8);
  const sums: number[] = [];
  for (let i = 0; i < 200; i++) {
    const moved = corners.map((p, j) => ({ x: p.x + 2 * z[i * 8 + 2 * j], y: p.y + 2 * z[i * 8 + 2 * j + 1] }));
    const r = sides(moved, k, g, hM);
    if (r) sums.push(r.longCm + r.shortCm);
  }
  const mean = sums.reduce((s, v) => s + v, 0) / Math.max(1, sums.length);
  const sd = Math.sqrt(sums.reduce((s, v) => s + (v - mean) ** 2, 0) / Math.max(1, sums.length - 1));
  return {
    longCm: m.longCm,
    shortCm: m.shortCm,
    longErrPct: ((m.longCm - A4_LONG_CM) / A4_LONG_CM) * 100,
    shortErrPct: ((m.shortCm - A4_SHORT_CM) / A4_SHORT_CM) * 100,
    diagonalCm: m.diagonalCm,
    distanceM: m.distanceM,
    suggestedHeightCm: input.heightCm * scale,
    tapSpreadPct: mean > 0 ? (sd / mean) * 100 : 0,
    focalSource: source,
  };
}

export type A4Fit = {
  /** Tilt change that gives the sheet its true shape (degrees, + = camera looks further down than gravity says). */
  tiltOffsetDeg: number;
  /** Height that then gives it its true size (cm). */
  heightCm: number;
  /** The sheet measured with both corrections (should be 29.7 × 21.0). */
  check: A4Result;
};

/**
 * Finds the tilt correction that gives the sheet its true long/short ratio, then the height that gives its true
 * size. Tilt mostly stretches the side along the road, so this works best with the sheet's long side pointing
 * along the road; at 45° the shape barely depends on tilt and the fit is not trusted (null).
 * Searched within ±6°; null if no value in that range gives the true shape.
 */
export function fitA4(corners: Point[], input: A4Input): A4Fit | null {
  const want = A4_LONG_CM / A4_SHORT_CM;
  const { k } = cameraMatrix(input);
  const ratioAt = (d: number) => {
    const r = sides(corners, k, gravityInCamera(input.gravity, d), 1);
    return r ? r.longCm / r.shortCm : null;
  };
  let best: { d: number; e: number } | null = null;
  for (let d = -6; d <= 6.0001; d += 0.05) {
    const r = ratioAt(d);
    if (r == null) continue;
    const e = Math.abs(r - want);
    if (!best || e < best.e) best = { d, e };
  }
  if (!best || best.e > 0.01) return null;
  // Refine around the best step.
  for (let d = best.d - 0.05; d <= best.d + 0.05; d += 0.001) {
    const r = ratioAt(d);
    if (r != null && Math.abs(r - want) < best.e) best = { d, e: Math.abs(r - want) };
  }
  // Sensitivity: how much the ratio moves per degree; too little = the sheet's orientation hides the tilt.
  const r1 = ratioAt(best.d - 0.5), r2 = ratioAt(best.d + 0.5);
  if (r1 == null || r2 == null || Math.abs(r2 - r1) < 0.02) return null;
  const atTilt = measureA4(corners, { ...input, tiltOffsetDeg: best.d });
  if (!atTilt) return null;
  const heightCm = atTilt.suggestedHeightCm;
  const check = measureA4(corners, { ...input, tiltOffsetDeg: best.d, heightCm });
  return check ? { tiltOffsetDeg: best.d, heightCm, check } : null;
}

export type SheetPick = {
  /** Index in the candidate list. */
  index: number;
  /** Corners in frame pixels. */
  corners: Point[];
  /** Long/short ratio measured with the gravity tilt, against the true 1.414 (fraction). */
  ratioErr: number;
  fit: A4Fit | null;
};

/**
 * Ranks four-sided shapes found in the photo by how much they look like an A4 sheet lying on the road: the shape
 * must be on the road (below the horizon), its long/short ratio within 25% of A4's with the measured tilt, and
 * best if a small tilt correction gives the exact shape. With a tape height, the size counts too. Best first.
 */
export function rankSheets(candidates: Point[][], input: Omit<A4Input, 'heightCm'> & { heightCm?: number | null }): SheetPick[] {
  const want = A4_LONG_CM / A4_SHORT_CM;
  const h = input.heightCm != null && input.heightCm > 0 ? input.heightCm : null;
  const { k } = cameraMatrix(input);
  const g = gravityInCamera(input.gravity, input.tiltOffsetDeg ?? 0);
  const out: (SheetPick & { score: number })[] = [];
  candidates.forEach((corners, index) => {
    if (corners.length !== 4) return;
    const m = sides(corners, k, g, (h ?? 100) / 100);
    if (!m || m.shortCm <= 0) return;
    const ratioErr = Math.abs(m.longCm / m.shortCm - want) / want;
    if (ratioErr > 0.25) return;
    const fit = fitA4(corners, { ...input, heightCm: h ?? 100 });
    // Size against the true sheet, only when a tape height gives real centimetres.
    const sizeErr = h != null ? Math.abs(m.longCm + m.shortCm - (A4_LONG_CM + A4_SHORT_CM)) / (A4_LONG_CM + A4_SHORT_CM) : 0;
    const score = (fit ? Math.abs(fit.tiltOffsetDeg) / 60 : 0.1 + ratioErr) + sizeErr;
    out.push({ index, corners, ratioErr, fit, score });
  });
  return out.sort((a, b) => a.score - b.score).map(({ score: _s, ...p }) => p);
}
