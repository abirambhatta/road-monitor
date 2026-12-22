import type { PotholeRecord, RideDetail } from '../../modules/road-detector';
import { isUnsure } from './priority';
import { repairFor, type Mix } from './repair';
import { ROAD_LABEL, ROAD_PRIORITY, roadAt } from './roads';

/** Columns of the export, in order. An empty cell means not measured. */
const FIELDS = [
  'id', 'ride_id', 'time', 'lat', 'lon', 'gps_accuracy_m', 'class', 'confidence', 'frames_seen', 'to_check',
  'road_type', 'road_name', 'priority', 'length_cm', 'width_cm', 'area_m2', 'size_category', 'depth_cm',
  'deep_part_cm', 'volume_l', 'depth_source', 'material_kg', 'density_kg_m3', 'density_source',
] as const;
type Value = string | number | boolean | null;
type Line = Record<(typeof FIELDS)[number], Value>;

const round = (v: number | null | undefined, digits: number) => (v == null ? null : Number(v.toFixed(digits)));

function line(p: PotholeRecord, ride: RideDetail, mix?: Mix | null): Line {
  const road = p.lat != null && p.lon != null ? roadAt(p.lat, p.lon, p.course_deg) : null;
  const size = p.size && !p.size.issue ? p.size : null;
  const depth = p.depth && !p.depth.issue && p.depth.typical_cm != null ? p.depth : null;
  const repair = repairFor(p, mix);
  const started = typeof ride.meta?.started === 'string' ? Date.parse(ride.meta.started) : NaN;
  return {
    id: p.id,
    ride_id: ride.name,
    time: Number.isFinite(started) ? new Date(started + p.t_best * 1000).toISOString() : null,
    lat: p.lat ?? null,
    lon: p.lon ?? null,
    gps_accuracy_m: round(p.gps_accuracy_m, 1),
    class: p.class,
    confidence: p.conf_best,
    frames_seen: p.frames_seen,
    to_check: isUnsure(p),
    road_type: road ? ROAD_LABEL[road.cls] : null,
    road_name: road?.name ?? null,
    priority: road ? ROAD_PRIORITY[road.cls] : 'Unknown',
    length_cm: size ? Math.round(size.length_cm) : null,
    width_cm: size ? Math.round(size.width_cm) : null,
    area_m2: size ? round(size.area_cm2 / 10000, 3) : null,
    size_category: size?.category ?? null,
    depth_cm: round(depth?.typical_cm, 1),
    deep_part_cm: round(depth?.deep_cm, 1),
    volume_l: round(repair?.volumeL, 1),
    depth_source: depth ? 'video' : null,
    material_kg: round(repair?.massKg, 1),
    density_kg_m3: repair?.massKg != null ? (mix?.densityKgM3 ?? null) : null,
    density_source: repair?.massKg != null ? (mix?.source || null) : null,
  };
}

function cell(v: Value): string {
  if (v == null) return '';
  let s = String(v);
  // A text starting with = + - @ would run as a formula in a spreadsheet.
  if (typeof v === 'string' && /^[=+\-@\t\r]/.test(s)) s = `'${s}`;
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

export function toCsv(ride: RideDetail, mix?: Mix | null): string {
  const lines = ride.potholes.map((p) => line(p, ride, mix));
  // The mark at the start makes Excel read Nepali road names correctly.
  return `\uFEFF${[FIELDS.join(','), ...lines.map((l) => FIELDS.map((f) => cell(l[f])).join(','))].join('\r\n')}\r\n`;
}

/** Potholes without a GPS position have no place on a map: they are left out here but are in the CSV file. */
export function toGeoJson(ride: RideDetail, mix?: Mix | null): string {
  const features = ride.potholes
    .filter((p) => p.lat != null && p.lon != null)
    .map((p) => ({
      type: 'Feature',
      geometry: { type: 'Point', coordinates: [p.lon, p.lat] },
      properties: line(p, ride, mix),
    }));
  return JSON.stringify({ type: 'FeatureCollection', attribution: 'Road names and types © OpenStreetMap contributors, ODbL', features }, null, 1);
}
