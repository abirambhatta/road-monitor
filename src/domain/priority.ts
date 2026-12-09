import type { PotholeRecord } from '../../modules/road-detector';
import { ROAD_RANK, roadAt, type RoadMatch } from './roads';

export type RankedPothole = { p: PotholeRecord; folder: string; road: RoadMatch };

/**
 * Priority order, for now:
 * 1. road class: main road, then secondary, local / galli, service lane, and potholes with no road found;
 * 2. within a class, how sure the app is: frames seen, then the model's best confidence.
 * Pothole size and depth are not measured yet, so they are not part of it. The bump reading is shown but not
 * used: it is not validated.
 */
export function rankPotholes(items: { p: PotholeRecord; folder: string }[]): RankedPothole[] {
  return items
    .map((x) => ({ ...x, road: x.p.lat != null && x.p.lon != null ? roadAt(x.p.lat, x.p.lon, x.p.course_deg) : unknownRoad }))
    .sort(
      (a, b) =>
        ROAD_RANK[a.road.cls] - ROAD_RANK[b.road.cls] ||
        b.p.frames_seen - a.p.frames_seen ||
        b.p.conf_best - a.p.conf_best,
    );
}

const unknownRoad: RoadMatch = { cls: 'unknown', name: null, distanceM: null };
