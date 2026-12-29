import { useSyncExternalStore } from 'react';

import { loadSettings, saveSettings } from '../../modules/road-detector';
import type { MountPosition } from '../domain/types';
import type { Mix } from '../domain/repair';

/** One vehicle and how the phone is mounted on it. Calibration values are measured, never guessed. */
export type Vehicle = {
  id: string;
  name: string;
  vehicle: 'car' | 'motorbike' | 'bus' | 'truck';
  mount: MountPosition;
  /** Height of the camera lens above the road, in cm. */
  heightCm: number | null;
  /** How that height was measured; missing for heights saved before 29 Dec 2026. */
  heightFrom?: 'tape' | 'LiDAR' | 'A4 check';
  /** ISO time the height was saved. */
  heightAt?: string;
  /** Set when a ride noticed that the mount had clearly been moved: the height should be measured again. */
  heightDue?: { at: string; tiltDeg: number; leanDeg: number } | null;
  /** Camera tilt below the horizon, from the motion sensors (degrees). */
  tiltDownDeg: number | null;
  /** Sideways lean of the picture, from the motion sensors (degrees, 0 = level). */
  leanDeg: number | null;
  /** ISO time of the last tilt reading. */
  tiltReadAt: string | null;
  /** Last A4 sheet check, if any. */
  a4?: A4Check | null;
};

/** Result of an A4 sheet check (one photo; corners found by the app or tapped). */
export type A4Check = {
  at: string;
  photo: string;
  /** Tape-measured camera height used for the measurement (cm); null when there was no tape height. */
  heightUsedCm: number | null;
  /** The sheet measured with the tape height (null without one). */
  longCm: number | null;
  shortCm: number | null;
  longErrPct: number | null;
  shortErrPct: number | null;
  distanceM: number | null;
  /** Size spread (1 s.d., %) from ±2 px corner placement. */
  tapSpreadPct: number | null;
  focalSource: string;
  stabilization: string;
  /** How the corners were set: "found", "found, then moved" or "tapped". Older checks: missing (tapped). */
  corners?: string;
  /** Tilt correction and height that give the sheet its true shape and size; null if no fit. */
  fitTiltOffsetDeg: number | null;
  fitHeightCm: number | null;
};

export type Setup = {
  vehicles: Vehicle[];
  activeId: string | null;
  /** Repair mix used for the material estimate; null until the user enters its density. */
  mix?: Mix | null;
};

const EMPTY: Setup = { vehicles: [], activeId: null };

let state: Setup = EMPTY;
let loaded = false;
const listeners = new Set<() => void>();

function emit() {
  listeners.forEach((l) => l());
}

async function load() {
  if (loaded) return;
  loaded = true;
  try {
    const text = await loadSettings();
    if (text) {
      const parsed = JSON.parse(text) as Partial<Setup>;
      state = { vehicles: parsed.vehicles ?? [], activeId: parsed.activeId ?? null, mix: parsed.mix ?? null };
      emit();
    }
  } catch {
    // A broken settings file starts empty rather than crashing the app.
  }
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  void load();
  return () => {
    listeners.delete(listener);
  };
}

export function useSetup(): Setup {
  return useSyncExternalStore(subscribe, () => state);
}

export function activeVehicle(s: Setup): Vehicle | undefined {
  return s.vehicles.find((v) => v.id === s.activeId) ?? s.vehicles[0];
}

/** Calibrated = both the height and the tilt are set. */
export function isCalibrated(v: Vehicle | undefined): boolean {
  return v != null && v.heightCm != null && v.tiltDownDeg != null;
}

export function updateSetup(change: (s: Setup) => Setup) {
  state = change(state);
  emit();
  saveSettings(JSON.stringify(state)).catch(() => {});
}

export function updateVehicle(id: string, change: Partial<Vehicle>) {
  updateSetup((s) => ({ ...s, vehicles: s.vehicles.map((v) => (v.id === id ? { ...v, ...change } : v)) }));
}

export function addVehicle(v: Omit<Vehicle, 'id' | 'heightCm' | 'tiltDownDeg' | 'leanDeg' | 'tiltReadAt'>) {
  const id = `veh-${Date.now().toString(36)}`;
  updateSetup((s) => ({
    ...s,
    vehicles: [...s.vehicles, { ...v, id, heightCm: null, tiltDownDeg: null, leanDeg: null, tiltReadAt: null }],
    activeId: id,
  }));
}

export function removeVehicle(id: string) {
  updateSetup((s) => {
    const vehicles = s.vehicles.filter((v) => v.id !== id);
    return { ...s, vehicles, activeId: s.activeId === id ? (vehicles[0]?.id ?? null) : s.activeId };
  });
}

/** Saves a newly measured camera height; any "measure again" note is done with. */
export function setHeight(id: string, heightCm: number, heightFrom: NonNullable<Vehicle['heightFrom']>, more: Partial<Vehicle> = {}) {
  updateVehicle(id, {
    heightCm: Math.round(heightCm * 10) / 10,
    heightFrom,
    heightAt: new Date().toISOString(),
    heightDue: null,
    ...more,
  });
}

/**
 * Calibration for pothole sizes (test build), as JSON for the camera view; undefined when not calibrated.
 * Always the height saved for the vehicle. The A4 check only checks it, unless its fitted height was chosen: then
 * the tilt correction fitted together with that height is used too, until the tilt is read again.
 */
export function sizingInfo(v: Vehicle | undefined): string | undefined {
  if (!v || !isCalibrated(v)) return undefined;
  const a4 = v.a4;
  const useFit = v.heightFrom === 'A4 check' && a4 != null && (!v.tiltReadAt || a4.at >= v.tiltReadAt);
  return JSON.stringify({
    heightCm: v.heightCm,
    tiltOffsetDeg: useFit ? (a4.fitTiltOffsetDeg ?? 0) : 0,
    calTiltDownDeg: v.tiltDownDeg,
    calLeanDeg: v.leanDeg,
    source: v.heightFrom ?? 'not recorded',
  });
}

/** What goes into ride.json as "setup" when a ride starts. */
export function rideInfo(v: Vehicle | undefined): string {
  return JSON.stringify(
    v
      ? {
          vehicleName: v.name,
          vehicle: v.vehicle,
          mount: v.mount,
          cameraHeightCm: v.heightCm,
          heightFrom: v.heightFrom,
          heightAt: v.heightAt,
          tiltDownDeg: v.tiltDownDeg,
          leanDeg: v.leanDeg,
          tiltReadAt: v.tiltReadAt,
          a4: v.a4 ?? null,
        }
      : { vehicleName: null },
  );
}
