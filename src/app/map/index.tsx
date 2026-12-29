import { router, useLocalSearchParams } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { useEffect, useMemo, useRef, useState } from 'react';
import { Image, Pressable, ScrollView, StyleSheet, Text, useWindowDimensions, View } from 'react-native';
import MapView, { Marker, Polyline } from 'react-native-maps';

import type { PotholeRecord } from '../../../modules/road-detector';
import { DayPicker } from '../../components/DayPicker';
import { ListRow, PotholeRow } from '../../components/rideList';
import { EmptyState, ui } from '../../components/ui';
import { groupPins } from '../../domain/groupPins';
import { matchTrack } from '../../domain/matchTrack';
import { isCrack, isUnsure, kindColor, kindOf } from '../../domain/priority';
import { ROAD_COLOR, ROAD_LABEL, ROADS_CREDIT, roadAt, type RoadMatch } from '../../domain/roads';
import { formatDistance, rideDay, rideTime, sureCount, useRideDays, useRideDetails, videoTime } from '../../state/rides';
import { color, font, radius, space, type } from '../../theme';

type Placed = PotholeRecord & { folder: string; lat: number; lon: number; road: RoadMatch };

const keyOf = (p: Placed) => `${p.folder}#${p.id}`;
/** Pins whose middles are closer than this (points on screen) are drawn as one. */
const PIN_GAP = 38;

const basename = (path: string) => path.split('/').filter(Boolean).pop() ?? path;

/**
 * Ride map: pick a day (and optionally one ride of it), see the route and a photo pin per pothole.
 * The route and the pins are drawn on the roads (see matchTrack); the recorded GPS itself is not changed.
 * Pins that would cover each other are drawn as one with a number; tapping it lists them.
 * Potholes the app is not sure about, cracks and manhole covers are off until their button is pressed.
 * Tapping a pin shows a small bubble; tapping the bubble opens the pothole's page in this tab, so back returns here.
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

  const matched = useMemo(() => {
    const out: Record<string, ReturnType<typeof matchTrack>> = {};
    for (const r of shown) out[r.folder] = matchTrack(details?.[r.folder]?.track ?? []);
    return out;
  }, [shown, details]);
  const everything: Placed[] = useMemo(() => {
    const out: Placed[] = [];
    for (const r of shown) {
      const ride = details?.[r.folder];
      for (const p of [...(ride?.potholes ?? []), ...(ride?.others ?? [])]) {
        if (p.lat != null && p.lon != null) {
          const at = matched[r.folder]?.place({ lat: p.lat, lon: p.lon }, p.t_best) ?? { lat: p.lat, lon: p.lon };
          // The road type is looked up from the recorded position, as in the priority list.
          out.push({ ...p, folder: r.folder, ...at, road: roadAt(p.lat, p.lon, p.course_deg) });
        }
      }
    }
    return out;
  }, [shown, details, matched]);
  const routes = useMemo(
    () =>
      shown
        .map((r) =>
          (matched[r.folder]?.line ?? details?.[r.folder]?.track ?? []).map((g) => ({ latitude: g.lat, longitude: g.lon })),
        )
        .filter((t) => t.length > 1),
    [shown, details, matched],
  );
  const total = shown.reduce((n, r) => n + sureCount(r), 0);
  const metres = shown.reduce((n, r) => n + r.distanceM, 0);
  const focus =
    params.focus && shownFolder === params.folder
      ? everything.find((p) => p.folder === params.folder && String(p.id) === params.focus)
      : undefined;

  // What is on the map besides the potholes the app is sure about; all off to start with, so it stays readable.
  const [extra, setExtra] = useState({ unsure: false, cracks: false, covers: false });
  const placed = useMemo(
    () => everything.filter((p) => p === focus || (p.class === 'pothole' && (extra.unsure || !isUnsure(p)))),
    [everything, focus, extra.unsure],
  );
  const dots = everything.filter(
    (p) =>
      p !== focus && p.class !== 'pothole' && (isCrack(p) ? extra.cracks : extra.covers) && (extra.unsure || !isUnsure(p)),
  );
  const count = (test: (p: Placed) => boolean) => everything.filter(test).length;
  const seen = (p: Placed) => extra.unsure || !isUnsure(p);
  const surePlaced = count((p) => p.class === 'pothole' && !isUnsure(p));
  const extras = [
    ['unsure', 'To check', count((p) => p.class === 'pothole' && isUnsure(p))],
    ['cracks', 'Cracks', count((p) => isCrack(p) && seen(p))],
    ['covers', 'Covers', count((p) => p.class === 'manhole' && seen(p))],
  ] as const;

  // Degrees of longitude per point on screen, in steps, so that moving the map does not regroup the pins.
  const { width } = useWindowDimensions();
  const [scale, setScale] = useState<number | null>(null);
  const groups = useMemo(() => {
    // The surest potholes first: they are the ones shown on top of a group.
    const order = placed
      .filter((p) => p !== focus)
      .sort((a, b) => Number(isUnsure(a)) - Number(isUnsure(b)) || b.frames_seen - a.frames_seen);
    return [...(focus ? [[focus]] : []), ...groupPins(order, scale == null ? 0 : scale * PIN_GAP)];
  }, [placed, focus, scale]);
  /** The group whose list is open. */
  const [listed, setListed] = useState<string[]>([]);
  const list = placed.filter((p) => listed.includes(keyOf(p)));
  const openPothole = (p: Placed) =>
    router.push({ pathname: '/map/pothole', params: { folder: p.folder, id: String(p.id) } });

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
      const pts = [...routes.flat(), ...everything.map((p) => ({ latitude: p.lat, longitude: p.lon }))];
      if (pts.length > 0) {
        map.current?.fitToCoordinates(pts, { edgePadding: { top: 160, right: 40, bottom: 120, left: 40 }, animated: true });
      }
    }, 300);
    return () => clearTimeout(t);
  }, [routes, everything, focus]);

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
      <MapView
        ref={map}
        style={StyleSheet.absoluteFill}
        showsUserLocation
        userInterfaceStyle="dark"
        onPress={(e) => {
          if (e.nativeEvent.action !== 'marker-press') setListed([]);
        }}
        onRegionChangeComplete={(g) => setScale(2 ** (Math.round(Math.log2(g.longitudeDelta / width) * 3) / 3))}
      >
        {routes.map((r, i) => (
          <Polyline key={i} coordinates={r} strokeColor={color.accent} strokeWidth={3} />
        ))}
        {dots.map((p) => (
          <Marker
            key={keyOf(p)}
            coordinate={{ latitude: p.lat, longitude: p.lon }}
            title={`${kindOf(p)} #${p.id} · ${Math.round(p.conf_best * 100)}%`}
            description={`${rideTime(basename(p.folder))} ride, ${videoTime(p.t_best)} in video · tap for details`}
            onPress={() => setListed([])}
            onCalloutPress={() => openPothole(p)}
          >
            <View style={[styles.dot, { backgroundColor: kindColor(p) }, isUnsure(p) && styles.pinUnsure]} />
          </Marker>
        ))}
        {groups.map((group) => {
          const p = group[0];
          const pin = (
            <View style={[styles.pin, isUnsure(p) && styles.pinUnsure, { borderColor: ROAD_COLOR[p.road.cls] }, focus === p && styles.pinFocus]}>
              {p.photoPath ? (
                <Image source={{ uri: `file://${p.photoPath}` }} style={styles.pinImg} />
              ) : (
                <View style={[styles.pinImg, styles.pinDot]} />
              )}
            </View>
          );
          const where = { latitude: p.lat, longitude: p.lon };
          return group.length > 1 ? (
            <Marker
              key={group.map(keyOf).join()}
              coordinate={where}
              accessibilityLabel={`${group.length} potholes close together`}
              onPress={() => setListed(group.map(keyOf))}
            >
              <View style={styles.group}>
                {pin}
                <View style={styles.badge}>
                  <Text style={styles.badgeText}>{group.length}</Text>
                </View>
              </View>
            </Marker>
          ) : (
            <Marker
              key={keyOf(p)}
              coordinate={where}
              zIndex={focus === p ? 1 : 0}
              title={`${kindOf(p)} #${p.id} · ${Math.round(p.conf_best * 100)}%`}
              description={`${p.road.name ?? ROAD_LABEL[p.road.cls]} · ${rideTime(basename(p.folder))} ride, ${videoTime(p.t_best)} in video · tap for details`}
              onPress={() => setListed([])}
              onCalloutPress={() => openPothole(p)}
            >
              {pin}
            </Marker>
          );
        })}
      </MapView>

      <Text style={styles.credit} pointerEvents="none">
        {ROADS_CREDIT}
      </Text>

      {list.length > 0 ? (
        <View style={styles.sheet}>
          <View style={styles.sheetHead}>
            <Text style={styles.sheetTitle}>{list.length} potholes here</Text>
            <Pressable onPress={() => setListed([])} hitSlop={12} accessibilityRole="button" accessibilityLabel="Close the list">
              <SymbolView name="xmark.circle.fill" size={24} tintColor={color.textMuted} />
            </Pressable>
          </View>
          <ScrollView>
            {list.map((p, i) => (
              <ListRow key={keyOf(p)} first={false} last={i === list.length - 1}>
                <PotholeRow p={p} onPress={() => openPothole(p)} />
              </ListRow>
            ))}
          </ScrollView>
        </View>
      ) : null}

      {/* Top: date, the rides of that day, and what is shown */}
      <View style={styles.top} pointerEvents="box-none">
        <DayPicker days={days} day={day} onChange={setDay} counts={counts} style={styles.picker} />
        {dayRides.length > 1 ? (
          <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.chips}>
            <Chip label="All rides" active={shownFolder == null} onPress={() => setOnly({ folder: null, request, day })} />
            {dayRides.map((r) => (
              <Chip
                key={r.folder}
                label={`${rideTime(r.name)} · ${sureCount(r)}●`}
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
                : `${total} pothole${total === 1 ? '' : 's'} · ${formatDistance(metres)}${surePlaced < total ? ` · ${total - surePlaced} without GPS` : ''}`}
          </Text>
        </View>
        {extras.some(([, , n]) => n > 0) ? (
          <View style={styles.extras}>
            {extras.map(([k, label, n]) =>
              n > 0 || extra[k] ? (
                <Chip key={k} label={`${label} ${n}`} active={extra[k]} onPress={() => setExtra((e) => ({ ...e, [k]: !e[k] }))} />
              ) : null,
            )}
          </View>
        ) : null}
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
  extras: { flexDirection: 'row', gap: space.sm },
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
  /** Crack or manhole cover, in the colour of its box. */
  dot: { width: 16, height: 16, borderRadius: 8, borderWidth: 2, borderColor: 'rgba(0,0,0,0.6)' },
  /** The app is not sure about it. */
  pinUnsure: { opacity: 0.45 },
  pinFocus: { width: 52, height: 52, borderRadius: 26, borderWidth: 3.5 },
  /** Room for the number at the corner: anything outside a marker's box is cut off. */
  group: { width: 52, height: 52, alignItems: 'center', justifyContent: 'center' },
  badge: {
    position: 'absolute',
    top: 0,
    right: 0,
    minWidth: 21,
    height: 21,
    paddingHorizontal: 5,
    borderRadius: 11,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: color.accent,
  },
  badgeText: { ...type.caption, lineHeight: 15, fontWeight: '700', color: color.accentInk },
  sheet: {
    position: 'absolute',
    left: space.md,
    right: space.md,
    bottom: 104,
    maxHeight: 300,
    borderRadius: radius.lg,
    overflow: 'hidden',
    backgroundColor: color.surface,
  },
  sheetHead: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    paddingHorizontal: space.lg,
    paddingVertical: space.md,
  },
  sheetTitle: { ...type.headline, color: color.text },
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
