import { useFocusEffect } from 'expo-router';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Image, Linking, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import MapView, { Marker, Polyline } from 'react-native-maps';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import {
  listRides,
  readRide,
  type PotholeRecord,
  type RideDetail,
  type RideSummary,
} from '../../../modules/road-detector';
import { EmptyState, ui } from '../../components/ui';
import { formatCoord, googleMapsUrl } from '../../domain/format';
import { color, font, radius, space, type } from '../../theme';

/** "2026-12-09_08-15-30" → "9 Dec, 08:15" */
function rideLabel(name: string): string {
  const m = /^(\d{4})-(\d{2})-(\d{2})_(\d{2})-(\d{2})/.exec(name);
  if (!m) return name;
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return `${Number(m[3])} ${months[Number(m[2]) - 1]}, ${m[4]}:${m[5]}`;
}

function videoTime(t: number): string {
  const s = Math.max(0, Math.round(t));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

/** Ride map: pick a saved ride, see its route and one dot per pothole; tap a dot for its photo. */
export default function MapScreen() {
  const insets = useSafeAreaInsets();
  const map = useRef<MapView>(null);
  const [rides, setRides] = useState<RideSummary[] | null>(null);
  const [folder, setFolder] = useState<string | null>(null);
  // Keyed by the folder it was read for, so a stale ride is never shown for a newly picked one.
  const [loaded, setLoaded] = useState<{ folder: string; ride: RideDetail | null } | null>(null);
  const [selected, setSelected] = useState<PotholeRecord | null>(null);
  const [error, setError] = useState<string | null>(null);

  // Reload the ride list each time the tab is opened (a ride may have just been recorded).
  useFocusEffect(
    useCallback(() => {
      let live = true;
      listRides()
        .then((r) => {
          if (!live) return;
          setRides(r);
          setFolder((f) => (f && r.some((x) => x.folder === f) ? f : (r[0]?.folder ?? null)));
        })
        .catch((e: Error) => live && setError(e.message));
      return () => {
        live = false;
      };
    }, []),
  );

  useEffect(() => {
    if (!folder) return;
    let live = true;
    readRide(folder)
      .then((r) => live && setLoaded({ folder, ride: r }))
      .catch((e: Error) => live && setError(e.message));
    return () => {
      live = false;
    };
  }, [folder]);

  const ride = loaded && loaded.folder === folder ? loaded.ride : null;
  const placed = useMemo(
    () => (ride?.potholes ?? []).filter((p) => p.lat != null && p.lon != null),
    [ride],
  );
  const route = useMemo(() => (ride?.track ?? []).map((g) => ({ latitude: g.lat, longitude: g.lon })), [ride]);

  // Zoom to the ride once it has loaded.
  useEffect(() => {
    const pts = [...route, ...placed.map((p) => ({ latitude: p.lat as number, longitude: p.lon as number }))];
    if (pts.length === 0) return;
    const t = setTimeout(() => {
      map.current?.fitToCoordinates(pts, {
        edgePadding: { top: 80, right: 40, bottom: 260, left: 40 },
        animated: true,
      });
    }, 300);
    return () => clearTimeout(t);
  }, [route, placed]);

  if (rides && rides.length === 0) {
    return (
      <ScrollView style={ui.screen} contentContainerStyle={styles.emptyWrap}>
        <EmptyState symbol="map" title="No rides yet">
          <Text style={[ui.body, styles.center]}>
            Record a ride on the Inspect tab. Each pothole found on the ride appears here as a dot with its photo.
          </Text>
        </EmptyState>
      </ScrollView>
    );
  }

  const summary = rides?.find((r) => r.folder === folder);
  const unplaced = (ride?.potholes.length ?? 0) - placed.length;

  return (
    <View style={ui.screen}>
      <MapView
        ref={map}
        style={StyleSheet.absoluteFill}
        showsUserLocation
        userInterfaceStyle="dark"
        onPress={() => setSelected(null)}
      >
        {route.length > 1 ? <Polyline coordinates={route} strokeColor={color.accent} strokeWidth={3} /> : null}
        {placed.map((p) => (
          <Marker
            key={p.id}
            coordinate={{ latitude: p.lat as number, longitude: p.lon as number }}
            pinColor={selected?.id === p.id ? color.accent : color.danger}
            onPress={(e) => {
              e.stopPropagation();
              setSelected(p);
            }}
          />
        ))}
      </MapView>

      {/* Ride picker */}
      <ScrollView
        horizontal
        showsHorizontalScrollIndicator={false}
        style={styles.picker}
        contentContainerStyle={styles.pickerContent}
      >
        {(rides ?? []).map((r) => (
          <Pressable
            key={r.folder}
            onPress={() => {
              setSelected(null);
              setFolder(r.folder);
            }}
            style={[styles.chip, r.folder === folder && styles.chipActive]}
          >
            <Text style={[styles.chipText, r.folder === folder && styles.chipTextActive]}>{rideLabel(r.name)}</Text>
            <Text style={styles.chipCount}>{r.hasPotholeRecords ? `${r.potholes} ●` : 'old'}</Text>
          </Pressable>
        ))}
      </ScrollView>

      {/* What the user is looking at, or the selected pothole */}
      <View style={[styles.card, { bottom: insets.bottom + 90 }]}>
        {error ? (
          <Text style={styles.cardText}>Could not read the ride: {error}</Text>
        ) : selected ? (
          <View style={styles.selected}>
            {selected.photoPath ? (
              <Image source={{ uri: `file://${selected.photoPath}` }} style={styles.photo} resizeMode="cover" />
            ) : (
              <View style={[styles.photo, styles.noPhoto]}>
                <Text style={styles.cardSmall}>No photo</Text>
              </View>
            )}
            <View style={styles.selectedText}>
              <Text style={styles.cardTitle}>
                Pothole #{selected.id} · {Math.round(selected.conf_best * 100)}%
              </Text>
              <Text style={styles.cardSmall}>
                At {videoTime(selected.t_best)} in the video · seen in {selected.frames_seen} frames
                {selected.view_clear === false ? ' · cut off at the frame edge' : ''}
              </Text>
              <Text style={styles.cardSmall}>
                GPS {selected.gps_accuracy_m != null ? `±${Math.round(selected.gps_accuracy_m)} m` : '?'} (
                {selected.gps_method}) · phone position
              </Text>
              {selected.lat != null && selected.lon != null ? (
                <Pressable
                  onPress={() =>
                    Linking.openURL(googleMapsUrl({ latitude: selected.lat as number, longitude: selected.lon as number }))
                  }
                >
                  <Text style={[styles.cardSmall, styles.link]}>
                    {formatCoord({ latitude: selected.lat, longitude: selected.lon })} · open in Maps
                  </Text>
                </Pressable>
              ) : null}
            </View>
          </View>
        ) : summary ? (
          <View>
            <Text style={styles.cardTitle}>
              {rideLabel(summary.name)} · {ride ? ride.potholes.length : summary.potholes} pothole
              {(ride ? ride.potholes.length : summary.potholes) === 1 ? '' : 's'}
            </Text>
            <Text style={styles.cardSmall}>
              {!summary.hasPotholeRecords
                ? 'Recorded before pothole records were added, so only the route is shown.'
                : route.length === 0
                  ? 'No GPS was recorded on this ride.'
                  : `Tap a red dot to see the pothole's photo.${unplaced > 0 ? ` ${unplaced} had no GPS fix.` : ''} Dots are where the phone was, a few metres behind the pothole.`}
            </Text>
          </View>
        ) : (
          <Text style={styles.cardText}>Loading rides…</Text>
        )}
      </View>
    </View>
  );
}

const styles = StyleSheet.create({
  emptyWrap: { padding: space.lg, paddingTop: space.xxl * 2 },
  center: { textAlign: 'center' },
  picker: { position: 'absolute', top: space.sm, left: 0, right: 0, maxHeight: 52 },
  pickerContent: { paddingHorizontal: space.lg, gap: space.sm },
  chip: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: space.sm,
    paddingHorizontal: space.md,
    height: 36,
    borderRadius: 18,
    backgroundColor: 'rgba(24,27,30,0.92)',
  },
  chipActive: { backgroundColor: 'rgba(242,182,50,0.92)' },
  chipText: { ...type.footnote, color: color.text, fontWeight: '600' },
  chipTextActive: { color: color.accentInk },
  chipCount: { ...type.caption, color: color.textMuted, fontFamily: font.mono },
  card: {
    position: 'absolute',
    left: space.lg,
    right: space.lg,
    padding: space.md,
    borderRadius: radius.lg,
    backgroundColor: 'rgba(24,27,30,0.95)',
  },
  cardTitle: { ...type.headline, color: color.text },
  cardText: { ...type.footnote, color: color.text },
  cardSmall: { ...type.footnote, color: color.textMuted, marginTop: 2 },
  link: { color: color.info },
  selected: { flexDirection: 'row', gap: space.md },
  selectedText: { flex: 1 },
  photo: { width: 120, height: 120, borderRadius: radius.md, backgroundColor: color.surfaceRaised },
  noPhoto: { alignItems: 'center', justifyContent: 'center' },
});
