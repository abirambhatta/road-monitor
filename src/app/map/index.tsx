import { router, useLocalSearchParams } from 'expo-router';
import { useEffect, useMemo, useRef, useState } from 'react';
import { Image, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import MapView, { Marker, Polyline } from 'react-native-maps';

import type { PotholeRecord } from '../../../modules/road-detector';
import { DayPicker } from '../../components/DayPicker';
import { EmptyState, ui } from '../../components/ui';
import { isUnsure } from '../../domain/priority';
import { ROAD_COLOR, ROAD_LABEL, ROADS_CREDIT, roadAt, type RoadMatch } from '../../domain/roads';
import { formatDistance, rideDay, rideTime, useRideDays, useRideDetails, videoTime } from '../../state/rides';
import { color, font, space, type } from '../../theme';

type Placed = PotholeRecord & { folder: string; lat: number; lon: number; road: RoadMatch };

const basename = (path: string) => path.split('/').filter(Boolean).pop() ?? path;

/**
 * Ride map: pick a day (and optionally one ride of it), see the route and a photo pin per pothole.
 * Tapping a pin shows a small bubble; tapping the bubble opens the pothole's page in History.
 * Opened from History with `folder` (and `focus` = pothole id) it jumps to that ride / pothole.
 */
export default function MapScreen() {
  const params = useLocalSearchParams<{ folder?: string; focus?: string; n?: string }>();
  const map = useRef<MapView>(null);
  const prefer = params.folder ? rideDay(basename(params.folder)) : null;
  const { rides, days, day, setDay, dayRides, counts, error } = useRideDays(prefer);

  // Which ride of the day is shown: all, or one folder. A new request from History resets it.
  const request = `${params.folder ?? ''}|${params.focus ?? ''}|${params.n ?? ''}`;
  const [only, setOnly] = useState<{ folder: string | null; request: string; day: string | null } | null>(null);
  const shownFolder =
    only && only.request === request && only.day === day
      ? only.folder
      : params.folder && dayRides.some((r) => r.folder === params.folder)
        ? params.folder
        : null;
  const shown = useMemo(
    () => (shownFolder ? dayRides.filter((r) => r.folder === shownFolder) : dayRides),
    [dayRides, shownFolder],
  );
  const { details } = useRideDetails(shown);

  const placed: Placed[] = useMemo(() => {
    const out: Placed[] = [];
    for (const r of shown) {
      for (const p of details?.[r.folder]?.potholes ?? []) {
        if (p.lat != null && p.lon != null) {
          out.push({ ...p, folder: r.folder, lat: p.lat, lon: p.lon, road: roadAt(p.lat, p.lon, p.course_deg) });
        }
      }
    }
    return out;
  }, [shown, details]);
  const routes = useMemo(
    () =>
      shown
        .map((r) => (details?.[r.folder]?.track ?? []).map((g) => ({ latitude: g.lat, longitude: g.lon })))
        .filter((t) => t.length > 1),
    [shown, details],
  );
  const total = shown.reduce((n, r) => n + r.potholes, 0);
  const metres = shown.reduce((n, r) => n + r.distanceM, 0);
  const focus =
    params.focus && shownFolder === params.folder
      ? placed.find((p) => p.folder === params.folder && String(p.id) === params.focus)
      : undefined;

  // Frame the shown rides, or zoom to the pothole asked for.
  useEffect(() => {
    const t = setTimeout(() => {
      if (focus) {
        map.current?.animateToRegion(
          { latitude: focus.lat, longitude: focus.lon, latitudeDelta: 0.002, longitudeDelta: 0.002 },
          400,
        );
        return;
      }
      const pts = [...routes.flat(), ...placed.map((p) => ({ latitude: p.lat, longitude: p.lon }))];
      if (pts.length > 0) {
        map.current?.fitToCoordinates(pts, { edgePadding: { top: 160, right: 40, bottom: 120, left: 40 }, animated: true });
      }
    }, 300);
    return () => clearTimeout(t);
  }, [routes, placed, focus]);

  if (rides && rides.length === 0) {
    return (
      <ScrollView style={ui.screen} contentContainerStyle={styles.emptyWrap}>
        <EmptyState symbol="map" title="No rides yet">
          <Text style={[ui.body, styles.center]}>
            Record a ride on the Inspect tab. Its route and a photo pin for each pothole appear here.
          </Text>
        </EmptyState>
      </ScrollView>
    );
  }

  const noGps = shown.length > 0 && shown.every((r) => r.gpsFixes === 0);

  return (
    <View style={ui.screen}>
      <MapView ref={map} style={StyleSheet.absoluteFill} showsUserLocation userInterfaceStyle="dark">
        {routes.map((r, i) => (
          <Polyline key={i} coordinates={r} strokeColor={color.accent} strokeWidth={3} />
        ))}
        {placed.map((p) => (
          <Marker
            key={`${p.folder}#${p.id}`}
            coordinate={{ latitude: p.lat, longitude: p.lon }}
            title={`Pothole #${p.id} · ${Math.round(p.conf_best * 100)}%`}
            description={`${p.road.name ?? ROAD_LABEL[p.road.cls]} · ${rideTime(basename(p.folder))} ride, ${videoTime(p.t_best)} in video · tap for details`}
            onCalloutPress={() =>
              router.push({ pathname: '/history/pothole', params: { folder: p.folder, id: String(p.id) } })
            }
          >
            <View style={[styles.pin, isUnsure(p) && styles.pinUnsure, { borderColor: ROAD_COLOR[p.road.cls] }, focus === p && styles.pinFocus]}>
              {p.photoPath ? (
                <Image source={{ uri: `file://${p.photoPath}` }} style={styles.pinImg} />
              ) : (
                <View style={[styles.pinImg, styles.pinDot]} />
              )}
            </View>
          </Marker>
        ))}
      </MapView>

      <Text style={styles.credit} pointerEvents="none">
        {ROADS_CREDIT}
      </Text>

      {/* Top: date, the rides of that day, and what is shown */}
      <View style={styles.top} pointerEvents="box-none">
        <DayPicker days={days} day={day} onChange={setDay} counts={counts} style={styles.picker} />
        {dayRides.length > 1 ? (
          <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.chips}>
            <Chip label="All rides" active={shownFolder == null} onPress={() => setOnly({ folder: null, request, day })} />
            {dayRides.map((r) => (
              <Chip
                key={r.folder}
                label={`${rideTime(r.name)} · ${r.potholes}●`}
                active={shownFolder === r.folder}
                onPress={() => setOnly({ folder: r.folder, request, day })}
              />
            ))}
          </ScrollView>
        ) : null}
        <View style={styles.infoPill}>
          <Text style={styles.infoText}>
            {error
              ? `Could not read rides: ${error}`
              : noGps
                ? 'No GPS was recorded on this ride'
                : `${total} pothole${total === 1 ? '' : 's'} · ${formatDistance(metres)}${placed.length < total ? ` · ${total - placed.length} without GPS` : ''}`}
          </Text>
        </View>
        {placed.length > 0 ? (
          <View style={styles.legend}>
            {(['main', 'secondary', 'local', 'lane'] as const).map((c) => (
              <View key={c} style={styles.legendItem}>
                <View style={[styles.legendDot, { backgroundColor: ROAD_COLOR[c] }]} />
                <Text style={styles.legendText}>{ROAD_LABEL[c].split(' ')[0]}</Text>
              </View>
            ))}
          </View>
        ) : null}
      </View>
    </View>
  );
}

function Chip({ label, active, onPress }: { label: string; active: boolean; onPress: () => void }) {
  return (
    <Pressable onPress={onPress} style={[styles.chip, active && styles.chipActive]}>
      <Text style={[styles.chipText, active && styles.chipTextActive]}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  emptyWrap: { padding: space.lg, paddingTop: space.xxl * 2 },
  center: { textAlign: 'center' },
  top: { position: 'absolute', top: space.sm, left: 0, right: 0, gap: space.sm, alignItems: 'center' },
  picker: { alignSelf: 'stretch', marginHorizontal: space.lg, backgroundColor: 'rgba(24,27,30,0.94)' },
  chips: { paddingHorizontal: space.lg, gap: space.sm },
  chip: {
    height: 32,
    paddingHorizontal: space.md,
    borderRadius: 16,
    justifyContent: 'center',
    backgroundColor: 'rgba(24,27,30,0.92)',
  },
  chipActive: { backgroundColor: 'rgba(242,182,50,0.95)' },
  chipText: { ...type.footnote, color: color.text, fontWeight: '600', fontFamily: font.mono },
  chipTextActive: { color: color.accentInk },
  infoPill: {
    paddingHorizontal: space.md,
    paddingVertical: 5,
    borderRadius: 14,
    backgroundColor: 'rgba(24,27,30,0.85)',
  },
  infoText: { ...type.caption, color: color.textMuted },
  pin: {
    width: 40,
    height: 40,
    borderRadius: 20,
    borderWidth: 2.5,
    borderColor: color.danger,
    backgroundColor: color.surface,
    overflow: 'hidden',
  },
  /** Seen only briefly: may not be a pothole. */
  pinUnsure: { opacity: 0.45 },
  pinFocus: { width: 52, height: 52, borderRadius: 26, borderWidth: 3.5 },
  legend: {
    flexDirection: 'row',
    gap: space.md,
    paddingHorizontal: space.md,
    paddingVertical: 4,
    borderRadius: 12,
    backgroundColor: 'rgba(24,27,30,0.85)',
  },
  legendItem: { flexDirection: 'row', alignItems: 'center', gap: 4 },
  legendDot: { width: 8, height: 8, borderRadius: 4 },
  legendText: { ...type.caption, color: color.textMuted },
  credit: {
    position: 'absolute',
    right: space.sm,
    bottom: 96,
    ...type.caption,
    fontSize: 10,
    color: 'rgba(236,233,226,0.7)',
    textShadowColor: 'rgba(0,0,0,0.8)',
    textShadowRadius: 3,
  },
  pinImg: { width: '100%', height: '100%' },
  pinDot: { backgroundColor: color.danger },
});
