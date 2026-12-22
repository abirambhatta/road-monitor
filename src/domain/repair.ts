import type { PotholeRecord } from '../../modules/road-detector';

/** The repair mix the user chose: compacted density from its data sheet, and where the number came from. */
export type Mix = { name: string; densityKgM3: number; source: string };

export type Repair = { volumeL: number; massKg: number | null };

/**
 * Volume and material for one pothole: area from the camera × depth from the video, × compacted density.
 * Null when the size or the depth is missing, not usable, or the hole reads as flat: nothing is guessed.
 * The depth is the middle value in the centre of the hole, which is deeper than its average, so this leans high.
 */
export function repairFor(p: PotholeRecord, mix?: Mix | null): Repair | null {
  const area = p.size && !p.size.issue ? p.size.area_cm2 : null;
  const depth = p.depth && !p.depth.issue ? p.depth.typical_cm : null;
  if (area == null || depth == null || !(area > 0) || !(depth > 0) || (p.depth?.deep_cm ?? 0) < 1.5) return null;
  const volumeL = (area * depth) / 1000;
  return { volumeL, massKg: mix && mix.densityKgM3 > 0 ? (volumeL * mix.densityKgM3) / 1000 : null };
}

export const formatKg = (kg: number) => `${kg < 10 ? kg.toFixed(1) : Math.round(kg)} kg`;
export const formatLitres = (l: number) => `${l < 10 ? l.toFixed(1) : Math.round(l)} litres`;
