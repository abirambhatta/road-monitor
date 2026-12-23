import { useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useMemo, useState } from 'react';

import { listRides, readRide, type RideDetail, type RideSummary } from '../../modules/road-detector';

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

/** Ride folders are named "2026-12-09_08-15-30" (phone's local time). Returns "2026-12-09". */
export function rideDay(name: string): string {
  return /^\d{4}-\d{2}-\d{2}/.exec(name)?.[0] ?? 'unknown';
}

/** "08:15" */
export function rideTime(name: string): string {
  const m = /_(\d{2})-(\d{2})/.exec(name);
  return m ? `${m[1]}:${m[2]}` : name;
}

/** "2026-12-09" → "Wed 9 Dec 2026" */
export function dayLabel(day: string, withYear = true): string {
  const [y, m, d] = day.split('-').map(Number);
  if (!y || !m || !d) return day;
  const wd = WEEKDAYS[new Date(y, m - 1, d).getDay()];
  return `${wd} ${d} ${MONTHS[m - 1]}${withYear ? ` ${y}` : ''}`;
}

/** "Today", "Yesterday" or "Wed 9 Dec 2026", for the ride list. */
export function dayHeading(day: string): string {
  const y = new Date();
  y.setDate(y.getDate() - 1);
  return day === todayKey() ? 'Today' : day === dayKey(y) ? 'Yesterday' : dayLabel(day);
}

/** Potholes of a ride without those seen only briefly (builds before v0.18 do not count these apart). */
export const sureCount = (r: RideSummary) => r.potholes - (r.toCheck ?? 0);

export function monthLabel(year: number, month0: number): string {
  return `${MONTHS[month0]} ${year}`;
}

export function todayKey(): string {
  return dayKey(new Date());
}

function dayKey(n: Date): string {
  return `${n.getFullYear()}-${String(n.getMonth() + 1).padStart(2, '0')}-${String(n.getDate()).padStart(2, '0')}`;
}

export function formatDistance(m: number): string {
  return m >= 1000 ? `${(m / 1000).toFixed(1)} km` : `${Math.round(m)} m`;
}

export function formatMinutes(s?: number): string | null {
  if (s == null) return null;
  return s < 60 ? `${Math.round(s)} s` : `${Math.round(s / 60)} min`;
}

/** "0:42" */
export function videoTime(t: number): string {
  const s = Math.max(0, Math.round(t));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

/**
 * Saved rides (reloaded each time the screen comes into focus), grouped by day, and the selected day.
 * The selection starts on the newest day with a ride.
 */
export function useRideDays(prefer: string | null = null) {
  const [rides, setRides] = useState<RideSummary[] | null>(null);
  // The day the user picked, remembered together with the `prefer` it was picked under, so a new
  // `prefer` (e.g. "show this pothole on the map") wins over an older pick.
  const [picked, setPicked] = useState<{ day: string; prefer: string | null } | null>(null);
  const [error, setError] = useState<string | null>(null);

  const reload = useCallback(() => {
    let live = true;
    listRides()
      .then((r) => live && setRides(r))
      .catch((e: Error) => live && setError(e.message));
    return () => {
      live = false;
    };
  }, []);
  useFocusEffect(reload);

  const byDay = useMemo(() => {
    const map = new Map<string, RideSummary[]>();
    for (const r of rides ?? []) {
      const d = rideDay(r.name);
      map.set(d, [...(map.get(d) ?? []), r]);
    }
    return map;
  }, [rides]);

  // Newest first.
  const days = useMemo(() => [...byDay.keys()].sort().reverse(), [byDay]);
  const day =
    picked && picked.prefer === prefer && byDay.has(picked.day)
      ? picked.day
      : prefer && byDay.has(prefer)
        ? prefer
        : (days[0] ?? null);
  const dayRides = useMemo(() => (day ? (byDay.get(day) ?? []) : []), [day, byDay]);
  const setDay = useCallback((d: string) => setPicked({ day: d, prefer }), [prefer]);

  // Potholes per day, for the calendar.
  const counts = useMemo(() => {
    const c: Record<string, number> = {};
    byDay.forEach((list, d) => {
      c[d] = list.reduce((n, r) => n + sureCount(r), 0);
    });
    return c;
  }, [byDay]);

  return { rides, days, byDay, day, setDay, dayRides, counts, error, reload };
}

/** Full records (potholes with photo paths, GPS track) for the given rides, keyed by folder. */
export function useRideDetails(rides: RideSummary[]) {
  // Read again when a ride's depths have been worked out since.
  const key = rides.map((r) => `${r.folder}${r.hasDepths ? '#depths' : ''}`).join('|');
  const [loaded, setLoaded] = useState<{ key: string; details: Record<string, RideDetail> } | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!key) return;
    let live = true;
    const folders = key.split('|').map((k) => k.replace(/#depths$/, ''));
    Promise.all(folders.map((f) => readRide(f)))
      .then((list) => {
        if (!live) return;
        const details: Record<string, RideDetail> = {};
        list.forEach((d, i) => {
          if (d) details[folders[i]] = d;
        });
        setLoaded({ key, details });
      })
      .catch((e: Error) => live && setError(e.message));
    return () => {
      live = false;
    };
  }, [key]);

  return { details: loaded && loaded.key === key ? loaded.details : null, error };
}
