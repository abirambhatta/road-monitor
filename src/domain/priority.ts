import type { PotholeRecord } from '../../modules/road-detector';
import { ROAD_RANK, roadAt, type RoadMatch } from './roads';

/**
 * Seen in too few frames to trust: most false readings (speed bumps, shadows, stains) are only seen briefly.
 * On the 1 December ride this caught 36 of 98 records, one of them among the 32 labelled potholes, so these are
 * shown apart and never hidden. A fast ride also gives fewer frames, so real potholes can land here.
 */
export const isUnsure = (p: PotholeRecord) => p.frames_seen < 8;

export type RankedPothole = { p: PotholeRecord; folder: string; road: RoadMatch };

/**
 * Priority order, for now:
 * 1. road class: main road, then secondary, local / galli, service lane, and potholes with no road found;
 * (Records seen only briefly come after all the others: see isUnsure.)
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
