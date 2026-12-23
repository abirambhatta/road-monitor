import { CELL, load } from './roads';

/**
 * Puts a ride's GPS line on the road network, for the map only: the recorded GPS and the exports stay as they are.
 *
 * GPS near buildings is often 5-20 m to one side for a while, so the line runs smoothly beside the road. Moving each
 * fix to its nearest road would jump to side streets, so the whole ride is looked at together: a hidden Markov model
 * (Newson & Krumm, 2009, "Hidden Markov map matching through noise and sparseness") picks the chain of road positions
 * that is close to the fixes and whose way along the roads is about as long as the way between the fixes.
 * "Not on a known road" is one of the choices, so a galli missing from OpenStreetMap keeps its GPS line.
 */

export type Fix = { lat: number; lon: number; t?: number; accuracy?: number };
export type LatLon = { lat: number; lon: number };
export type MatchedTrack = {
  line: LatLon[];
  /** Where a position recorded at `t` seconds of the ride belongs on `line`; null when it cannot be told. */
  place: (p: LatLon, t: number) => LatLon | null;
  /** Share of the ride's length that was put on a road (0-1). */
  onRoad: number;
};

const STEP_M = 8; // fixes closer together than this say little about direction
const REACH_M = 40; // roads farther than this from a fix are not considered
const MAX_ACCURACY_M = 35;
const MAX_SPEED = 40; // m/s; a faster jump is a GPS error
const SIGMA_M = 10; // usual sideways GPS error
const BETA_M = 6; // usual difference between the way along the road and the way between two fixes
const OFF_COST = 2.6; // per fix off the roads: as bad as a road about 23 m away
const SWITCH_COST = 2; // leaving or joining the roads
const JUMP_M = 3; // the same, for the step onto or off the roads
const MAX_CANDIDATES = 10;

type XY = { x: number; y: number };
/** `seg` = -1: not on a road. `u` = 0-1 along the segment. */
type State = XY & { seg: number; u: number; cost: number };
type Step = { cost: number; from: number; path: XY[] };

/** Which of these road segments meet at each road point. */
function network(ids: Iterable<number>) {
  const { segs } = load();
  const nodes = new Map<number, number>();
  const a = new Map<number, number>(), b = new Map<number, number>();
  const at: number[][] = [], lat: number[] = [], lon: number[] = [];
  const node = (la: number, lo: number, seg: number) => {
    const key = Math.round(la * 1e5) * 1e8 + Math.round(lo * 1e5);
    let n = nodes.get(key);
    if (n == null) {
      n = at.length;
      nodes.set(key, n);
      at.push([]);
      lat.push(la);
      lon.push(lo);
    }
    at[n].push(seg);
    return n;
  };
  for (const id of ids) {
    const s = segs[id];
    a.set(id, node(s.a, s.b, id));
    b.set(id, node(s.c, s.d, id));
  }
  return { a, b, at, lat, lon };
}

const dist = (p: XY, q: XY) => Math.hypot(p.x - q.x, p.y - q.y);

export function matchTrack(track: Fix[]): MatchedTrack | null {
  const start = track.find((f) => (f.accuracy ?? 0) <= MAX_ACCURACY_M);
  if (!start) return null;
  // Metres east and north of the first fix.
  const kx = Math.cos((start.lat * Math.PI) / 180) * 111_320, ky = 110_860;
  const xy = (p: LatLon): XY => ({ x: (p.lon - start.lon) * kx, y: (p.lat - start.lat) * ky });
  const back = (p: XY): LatLon => ({ lat: start.lat + p.y / ky, lon: start.lon + p.x / kx });

  const kept: (XY & { t?: number; lat: number; lon: number })[] = [];
  for (const f of track) {
    if (f.accuracy != null && f.accuracy > MAX_ACCURACY_M) continue;
    const p = { ...xy(f), t: f.t, lat: f.lat, lon: f.lon };
    const last = kept[kept.length - 1];
    if (last) {
      const d = dist(last, p);
      if (d < STEP_M) continue;
      if (f.t != null && last.t != null && d > MAX_SPEED * Math.max(1, f.t - last.t)) continue;
    }
    kept.push(p);
  }
  if (kept.length < 2) return null;

  const { segs, grid } = load();
  // Only the roads around the ride (cells of about 200 m): indexing the whole valley would hold up the map.
  const around = new Set<number>(), cells = new Set<string>();
  for (const p of kept) {
    const r = Math.floor(p.lat / CELL), c = Math.floor(p.lon / CELL);
    for (let i = -1; i <= 1; i++) for (let j = -1; j <= 1; j++) cells.add(`${r + i},${c + j}`);
  }
  for (const c of cells) for (const id of grid.get(c) ?? []) around.add(id);
  const net = network(around);
  const point = (n: number) => xy({ lat: net.lat[n], lon: net.lon[n] });
  const length = (s: number) => dist(point(net.a.get(s)!), point(net.b.get(s)!));

  const candidates = (p: (typeof kept)[number]): State[] => {
    const seen = new Set<number>();
    const out: State[] = [];
    const r = Math.floor(p.lat / CELL), c = Math.floor(p.lon / CELL);
    for (let i = -1; i <= 1; i++) {
      for (let j = -1; j <= 1; j++) {
        for (const id of grid.get(`${r + i},${c + j}`) ?? []) {
          if (seen.has(id)) continue;
          seen.add(id);
          const s = segs[id];
          const a = xy({ lat: s.a, lon: s.b }), b = xy({ lat: s.c, lon: s.d });
          const dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy;
          if (len2 === 0) continue;
          const u = Math.max(0, Math.min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2));
          const q = { x: a.x + u * dx, y: a.y + u * dy };
          const d = dist(p, q);
          if (d <= REACH_M) out.push({ ...q, seg: id, u, cost: 0.5 * (d / SIGMA_M) ** 2 });
        }
      }
    }
    out.sort((m, n) => m.cost - n.cost);
    return [...out.slice(0, MAX_CANDIDATES), { x: p.x, y: p.y, seg: -1, u: 0, cost: OFF_COST }];
  };

  /** Shortest ways along the roads from one position to each of the next ones, up to `limit` metres. */
  const routes = (from: State, to: State[], limit: number): ({ d: number; path: XY[] } | null)[] => {
    const best = new Map<number, { d: number; prev: number }>();
    const open: { n: number; d: number }[] = [];
    const reach = (n: number, d: number, prev: number) => {
      const old = best.get(n);
      if (d > limit || (old && old.d <= d)) return;
      best.set(n, { d, prev });
      open.push({ n, d });
    };
    const len = length(from.seg);
    reach(net.a.get(from.seg)!, from.u * len, -1);
    reach(net.b.get(from.seg)!, (1 - from.u) * len, -1);
    while (open.length) {
      let k = 0;
      for (let i = 1; i < open.length; i++) if (open[i].d < open[k].d) k = i;
      const { n, d } = open[k];
      open[k] = open[open.length - 1];
      open.pop();
      if (best.get(n)!.d < d) continue;
      for (const s of net.at[n]) reach(net.a.get(s) === n ? net.b.get(s)! : net.a.get(s)!, d + length(s), n);
    }
    return to.map((c) => {
      if (c.seg < 0) return null;
      const l = length(c.seg);
      let d = Infinity, last = -1;
      if (c.seg === from.seg) d = Math.abs(c.u - from.u) * l;
      const endA = net.a.get(c.seg)!, endB = net.b.get(c.seg)!;
      const viaA = best.get(endA), viaB = best.get(endB);
      if (viaA && viaA.d + c.u * l < d) [d, last] = [viaA.d + c.u * l, endA];
      if (viaB && viaB.d + (1 - c.u) * l < d) [d, last] = [viaB.d + (1 - c.u) * l, endB];
      if (d > limit) return null;
      const path: XY[] = [{ x: c.x, y: c.y }];
      for (let n = last; n !== -1; n = best.get(n)!.prev) path.push(point(n));
      path.push({ x: from.x, y: from.y });
      return { d, path: path.reverse() };
    });
  };

  // Viterbi: the cheapest chain of positions. Going off the roads is always possible, so there is always a chain.
  const layers: State[][] = [candidates(kept[0])];
  const steps: Step[][] = [layers[0].map((s) => ({ cost: s.cost, from: -1, path: [] }))];
  for (let i = 1; i < kept.length; i++) {
    const prev = layers[i - 1], now = candidates(kept[i]);
    const gap = dist(kept[i - 1], kept[i]);
    const step: Step[] = now.map(() => ({ cost: Infinity, from: -1, path: [] }));
    prev.forEach((a, ai) => {
      const base = steps[i - 1][ai].cost;
      if (base === Infinity) return;
      const ways = a.seg >= 0 ? routes(a, now, gap * 2 + 60) : null;
      now.forEach((b, bi) => {
        const way = ways?.[bi];
        let extra: number;
        if (a.seg >= 0 && b.seg >= 0) {
          if (!way) return;
          extra = Math.abs(way.d - gap) / BETA_M;
        } else if (a.seg < 0 && b.seg < 0) extra = 0;
        // Leaving or joining a road where it is close by, not with a jump sideways.
        else extra = SWITCH_COST + Math.abs(dist(a, b) - gap) / JUMP_M;
        const cost = base + extra + b.cost;
        if (cost < step[bi].cost) step[bi] = { cost, from: ai, path: way?.path ?? [{ x: a.x, y: a.y }, { x: b.x, y: b.y }] };
      });
    });
    layers.push(now);
    steps.push(step);
  }

  const last = steps[steps.length - 1];
  let at = last.reduce((m, s, i) => (s.cost < last[m].cost ? i : m), 0);
  const pieces: XY[][] = [];
  let road = 0, all = 0;
  for (let i = kept.length - 1; i > 0; i--) {
    const s = steps[i][at];
    const gap = dist(kept[i - 1], kept[i]);
    all += gap;
    if (layers[i][at].seg >= 0 && layers[i - 1][s.from].seg >= 0) road += gap;
    pieces.push(s.path);
    at = s.from;
  }
  pieces.reverse();

  const line: XY[] = [pieces[0][0]];
  for (const piece of pieces) {
    for (const p of piece) if (dist(p, line[line.length - 1]) > 0.05) line.push(p);
  }

  const place = (p: LatLon, t: number): LatLon | null => {
    // The pair of fixes around that moment, then how far between them the recorded position is.
    let i = -1;
    for (let k = 0; k + 1 < kept.length; k++) {
      const t0 = kept[k].t;
      if (t0 != null && t0 <= t) i = k;
    }
    if (i < 0) i = kept.findIndex((k) => k.t != null) - 1;
    if (i < 0) i = 0;
    const a = kept[i], b = kept[i + 1], q = xy(p);
    const dx = b.x - a.x, dy = b.y - a.y;
    const u = Math.max(0, Math.min(1, ((q.x - a.x) * dx + (q.y - a.y) * dy) / (dx * dx + dy * dy)));
    const piece = pieces[i];
    // Not near this part of the line at all: leave it where it was recorded.
    if (dist(q, { x: a.x + u * dx, y: a.y + u * dy }) > 25) return null;
    let left = u * piece.reduce((n, v, k) => (k ? n + dist(piece[k - 1], v) : 0), 0);
    for (let k = 1; k < piece.length; k++) {
      const d = dist(piece[k - 1], piece[k]);
      if (left <= d && d > 0) {
        const f = left / d;
        return back({ x: piece[k - 1].x + f * (piece[k].x - piece[k - 1].x), y: piece[k - 1].y + f * (piece[k].y - piece[k - 1].y) });
      }
      left -= d;
    }
    return back(piece[piece.length - 1]);
  };

  return { line: line.map(back), place, onRoad: all > 0 ? road / all : 0 };
}
