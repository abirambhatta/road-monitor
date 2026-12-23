/**
 * Which road a pothole is on, from a bundled OpenStreetMap road file for the Kathmandu Valley
 * (assets/data/roads_ktm.json, made by ml/tools/osm_roads.py). Works offline; no location leaves the phone.
 * Road data © OpenStreetMap contributors, ODbL: show `ROADS_CREDIT` wherever road names or classes appear.
 *
 * Note: in Kathmandu most gallis are tagged as ordinary residential roads in OSM, so "local" covers both.
 */

export const ROADS_CREDIT = 'Roads © OpenStreetMap contributors';

export type RoadClass = 'main' | 'secondary' | 'local' | 'lane';

export const ROAD_LABEL: Record<RoadClass | 'unknown', string> = {
  main: 'Main road',
  secondary: 'Secondary road',
  local: 'Local road or galli',
  lane: 'Service lane or track',
  unknown: 'Road not found',
};

/** Lower = more important (used for priority). */
export const ROAD_RANK: Record<RoadClass | 'unknown', number> = { main: 0, secondary: 1, local: 2, lane: 3, unknown: 4 };

/** Repair priority from the road type: OSM trunk/primary = High, secondary/tertiary = Medium, the rest = Low. */
export const ROAD_PRIORITY: Record<RoadClass | 'unknown', 'High' | 'Medium' | 'Low' | 'Unknown'> = {
  main: 'High',
  secondary: 'Medium',
  local: 'Low',
  lane: 'Low',
  unknown: 'Unknown',
};

export const ROAD_COLOR: Record<RoadClass | 'unknown', string> = {
  main: '#E5654B',
  secondary: '#F2B632',
  local: '#7FB0D6',
  lane: '#8E8E93',
  unknown: '#5A5F66',
};

export type RoadMatch = { cls: RoadClass | 'unknown'; name: string | null; distanceM: number | null };

type RoadFile = { classes: RoadClass[]; names: string[]; ways: number[][]; bbox: number[]; osm_timestamp?: string };
export type Segment = { a: number; b: number; c: number; d: number; cls: number; name: number }; // lat1, lon1, lat2, lon2

export const CELL = 0.002; // grid cell in degrees (~200 m)
const MAX_M = 30; // farther than this from every road = not found (GPS error is often 5-15 m)

let index: { segs: Segment[]; grid: Map<string, number[]>; file: RoadFile } | null = null;

export function load() {
  if (index) return index;
  // Required lazily so the 3.6 MB file is only read when a road is first looked up.
  const file = require('../../assets/data/roads_ktm.json') as RoadFile;
  const segs: Segment[] = [];
  const grid = new Map<string, number[]>();
  for (const w of file.ways) {
    let lat = 0;
    let lon = 0;
    let pLat = 0;
    let pLon = 0;
    for (let i = 2; i + 1 < w.length; i += 2) {
      lat += w[i];
      lon += w[i + 1];
      if (i > 2) {
        const s: Segment = { a: pLat / 1e5, b: pLon / 1e5, c: lat / 1e5, d: lon / 1e5, cls: w[0], name: w[1] };
        const id = segs.push(s) - 1;
        const r0 = Math.floor(Math.min(s.a, s.c) / CELL), r1 = Math.floor(Math.max(s.a, s.c) / CELL);
        const c0 = Math.floor(Math.min(s.b, s.d) / CELL), c1 = Math.floor(Math.max(s.b, s.d) / CELL);
        for (let r = r0; r <= r1; r++) {
          for (let c = c0; c <= c1; c++) {
            const k = `${r},${c}`;
            const list = grid.get(k);
            if (list) list.push(id);
            else grid.set(k, [id]);
          }
        }
      }
      pLat = lat;
      pLon = lon;
    }
  }
  index = { segs, grid, file };
  return index;
}

/** Distance (m) from a point to a segment and the segment's bearing (degrees), on a local flat projection. */
function measure(lat: number, lon: number, s: Segment) {
  const k = Math.cos((lat * Math.PI) / 180) * 111_320;
  const ax = (s.b - lon) * k, ay = (s.a - lat) * 110_540;
  const bx = (s.d - lon) * k, by = (s.c - lat) * 110_540;
  const dx = bx - ax, dy = by - ay;
  const len2 = dx * dx + dy * dy;
  const u = len2 > 0 ? Math.max(0, Math.min(1, -(ax * dx + ay * dy) / len2)) : 0;
  const px = ax + u * dx, py = ay + u * dy;
  const bearing = ((Math.atan2(dx, dy) * 180) / Math.PI + 360) % 360;
  return { dist: Math.hypot(px, py), bearing };
}

/**
 * The road at a position. With `courseDeg` (riding direction from GPS), a road running the same way
 * (either direction) is preferred over a nearer cross street, which helps at junctions.
 */
export function roadAt(lat: number, lon: number, courseDeg?: number | null): RoadMatch {
  const { segs, grid, file } = load();
  const [s0, w0, n0, e0] = file.bbox;
  if (lat < s0 || lat > n0 || lon < w0 || lon > e0) return { cls: 'unknown', name: null, distanceM: null };
  const r = Math.floor(lat / CELL), c = Math.floor(lon / CELL);
  let best: { score: number; dist: number; seg: Segment } | null = null;
  for (let i = -1; i <= 1; i++) {
    for (let j = -1; j <= 1; j++) {
      for (const id of grid.get(`${r + i},${c + j}`) ?? []) {
        const s = segs[id];
        const m = measure(lat, lon, s);
        if (m.dist > MAX_M) continue;
        let score = m.dist;
        if (courseDeg != null) {
          const diff = Math.abs(((m.bearing - courseDeg + 540) % 360) - 180); // 0 = same way, 180 = opposite
          const off = Math.min(diff, 180 - diff); // either direction along the road
          if (off > 35) score += 15;
        }
        if (!best || score < best.score) best = { score, dist: m.dist, seg: s };
      }
    }
  }
  if (!best) return { cls: 'unknown', name: null, distanceM: null };
  return {
    cls: file.classes[best.seg.cls] ?? 'unknown',
    name: best.seg.name >= 0 ? file.names[best.seg.name] : null,
    distanceM: Math.round(best.dist),
  };
}

/** When the bundled road data was taken from OpenStreetMap (ISO time), for the credit line. */
export function roadsDate(): string | null {
  return load().file.osm_timestamp ?? null;
}
