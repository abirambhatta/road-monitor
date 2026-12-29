import type { PotholeRecord, RideDetail } from '../../modules/road-detector';
import { ROAD_RANK, roadAt, type RoadMatch } from './roads';

/**
 * Not sure enough to count as a pothole: checked in fewer than 8 frames, or less than 40% confident at its closest
 * view. Cloth, wet stains, shadows and covers often end up here. On the rides of 23 December (101 records sorted by
 * eye, not ground truth) 19 of 29 real potholes and 12 of 41 wrong ones stay above it, so these are shown apart and
 * never deleted. The native side uses the same limits (LabelStabiliser.swift, RideStore.swift).
 */
export const isUnsure = (p: PotholeRecord) => p.frames_seen < 8 || p.conf_best < 0.4;

/** What a record is called on screen. */
const KIND: Record<string, string> = {
  pothole: 'Pothole',
  crack: 'Crack',
  alligator_crack: 'Alligator crack',
  manhole: 'Manhole cover',
};
export const kindOf = (p: PotholeRecord) => KIND[p.class] ?? p.class;
/** Colour of its box on the live picture (BoxedVideoExporter.colors). */
export const kindColor = (p: PotholeRecord) =>
  p.class === 'manhole' ? '#BF8CF2' : p.class === 'crack' ? '#FAD933' : p.class === 'alligator_crack' ? '#FA991A' : '#F2453B';
export const isCrack = (p: PotholeRecord) => p.class === 'crack' || p.class === 'alligator_crack';

export type RankedPothole = { p: PotholeRecord; folder: string; road: RoadMatch };

/** Kinds of record a ride can show. Potholes are the main one. */
export const DAMAGE = [
  ['potholes', 'Potholes'],
  ['cracks', 'Cracks'],
  ['covers', 'Covers'],
] as const;
export type Damage = (typeof DAMAGE)[number][0];

export function recordsOf(ride: RideDetail | undefined, kind: Damage): PotholeRecord[] {
  if (kind === 'potholes') return ride?.potholes ?? [];
  return (ride?.others ?? []).filter((p) => isCrack(p) === (kind === 'cracks'));
}

/** The camera height that the video and the GPS speed suggest for a ride, when it clearly disagrees with the one used. */
export function heightDoubt(ride: RideDetail | undefined): { usedCm: number; gpsCm: number } | null {
  const setup = ride?.meta?.setup as { cameraHeightCm?: number } | undefined;
  const used = setup?.cameraHeightCm;
  const all = (ride?.potholes ?? []).flatMap((p) => p.depth?.gps_height_cm ?? []).sort((a, b) => a - b);
  // Rough: on the two long rides of 23 December half of the readings lay within about 10% of the middle one, and the
  // middle ones (136 and 139 cm) were 13-18% above the tape. So it needs 10 readings and a gap of more than 20%.
  if (!used || all.length < 10) return null;
  const gps = all[Math.floor(all.length / 2)];
  return Math.abs(gps / used - 1) > 0.2 ? { usedCm: used, gpsCm: gps } : null;
}

/**
 * Priority order, for now:
 * 1. road class: main road, then secondary, local / galli, service lane, and potholes with no road found;
 * (Records the app is not sure about come after all the others: see isUnsure.)
 * 2. within a class, how sure the app is: frames seen, then the model's best confidence.
 * Pothole size and depth are not measured yet, so they are not part of it. The bump reading is shown but not
 * used: it is not validated.
 */
export function rankPotholes(items: { p: PotholeRecord; folder: string }[]): RankedPothole[] {
  return items
    .map((x) => ({ ...x, road: x.p.lat != null && x.p.lon != null ? roadAt(x.p.lat, x.p.lon, x.p.course_deg) : unknownRoad }))
    .sort(
      (a, b) =>
        Number(isUnsure(a.p)) - Number(isUnsure(b.p)) ||
        ROAD_RANK[a.road.cls] - ROAD_RANK[b.road.cls] ||
        b.p.frames_seen - a.p.frames_seen ||
        b.p.conf_best - a.p.conf_best,
    );
}

const unknownRoad: RoadMatch = { cls: 'unknown', name: null, distanceM: null };
