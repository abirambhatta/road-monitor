import { activateKeepAwakeAsync, deactivateKeepAwake } from 'expo-keep-awake';
import { router } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { useEffect, useMemo, useState } from 'react';
import { Alert, Image, Share, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';

import {
  addBoxedVideoProgressListener,
  addDepthProgressListener,
  deleteRide,
  makeBoxedVideo,
  measureDepths,
  writeExport,
  type PotholeRecord,
  type RideSummary,
} from '../../../modules/road-detector';
import { DayPicker } from '../../components/DayPicker';
import { EmptyState, Group, Row, ui, useContentStyle } from '../../components/ui';
import { isUnsure, rankPotholes } from '../../domain/priority';
import { toCsv, toGeoJson } from '../../domain/export';
import { formatKg, repairFor } from '../../domain/repair';
import { ROAD_COLOR, ROAD_LABEL, ROAD_PRIORITY, ROADS_CREDIT, type RoadMatch } from '../../domain/roads';
import { useSetup } from '../../state/setup';
import {
  formatDistance,
  formatMinutes,
  rideTime,
  useRideDays,
  useRideDetails,
  videoTime,
} from '../../state/rides';
import { color, font, radius, space, type } from '../../theme';

/** History: pick a day, see each ride of that day and every pothole found on it. */
export default function HistoryScreen() {
  const content = useContentStyle();
  const { rides, days, day, setDay, dayRides, counts, error, reload } = useRideDays();
  const { details } = useRideDetails(dayRides);
  const { mix } = useSetup();
  const [view, setView] = useState<'rides' | 'priority'>('rides');
  /** Rides whose "seen only briefly" records are unfolded. */
  const [open, setOpen] = useState<Record<string, boolean>>({});
  /** "Make boxed video" or "Measure depths" running for one ride (progress 0-1). */
  const [making, setMaking] = useState<{ folder: string; progress: number; job: 'video' | 'depths' } | null>(null);

  useEffect(() => {
    const update = (job: 'video' | 'depths') => (e: { folder: string; progress: number }) =>
      setMaking((m) => (m && m.folder === e.folder && m.job === job ? { ...m, progress: e.progress } : m));
    const subs = [addBoxedVideoProgressListener(update('video')), addDepthProgressListener(update('depths'))];
    return () => subs.forEach((s) => s.remove());
  }, []);
  // iOS stops video encoding when the screen locks, so keep it on while the video is made.
  useEffect(() => {
    if (making) activateKeepAwakeAsync('history-boxed-video');
    else deactivateKeepAwake('history-boxed-video');
  }, [making]);
  useEffect(
    () => () => {
      void deactivateKeepAwake('history-boxed-video');
    },
    [],
  );
  const ranked = useMemo(
    () =>
      view === 'priority' && details
        ? rankPotholes(dayRides.flatMap((r) => (details[r.folder]?.potholes ?? []).map((p) => ({ p, folder: r.folder }))))
        : [],
    [view, details, dayRides],
  );

  if (rides && rides.length === 0) {
    return (
      <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
        <EmptyState symbol="list.bullet.rectangle" title="No rides yet">
          <Text style={[ui.body, styles.center]}>
            Start an inspection on the Inspect tab. Each ride and the potholes found on it show up here, by date.
          </Text>
        </EmptyState>
      </ScrollView>
    );
  }

  // Records seen only briefly are not counted here; until the details are loaded, all records are.
  const potholes = dayRides.reduce(
    (n, r) => n + (details?.[r.folder]?.potholes.filter((p) => !isUnsure(p)).length ?? r.potholes),
    0,
  );
  const metres = dayRides.reduce((n, r) => n + r.distanceM, 0);

  const remake = (r: RideSummary) => {
    if (making) return;
    setMaking({ folder: r.folder, progress: 0, job: 'video' });
    makeBoxedVideo(r.folder)
      .then((res) => {
        Alert.alert(
          'Video with boxes made',
          res?.savedToPhotos ? 'Saved to Photos and in Files › Road Monitor.' : 'Saved in Files › Road Monitor.',
        );
        reload();
      })
      .catch((e: Error) => Alert.alert('Not made', e.message))
      .finally(() => setMaking(null));
  };

  const measure = (r: RideSummary) => {
    if (making) return;
    setMaking({ folder: r.folder, progress: 0, job: 'depths' });
    measureDepths(r.folder)
      .then((res) => {
        if (res) Alert.alert('Depths measured', `${res.measured} of ${res.potholes} potholes gave a depth.`);
        reload();
      })
      .catch((e: Error) => Alert.alert('Not measured', e.message))
      .finally(() => setMaking(null));
  };

  const share = async (r: RideSummary, kind: 'csv' | 'geojson') => {
    const d = details?.[r.folder];
    if (!d) return;
    try {
      const path = await writeExport(r.folder, `potholes_${r.name}.${kind}`, kind === 'csv' ? toCsv(d, mix) : toGeoJson(d, mix));
      if (path) await Share.share({ url: `file://${encodeURI(path)}` });
      else Alert.alert('Not exported', 'This build of the app cannot save exports.');
    } catch (e) {
      Alert.alert('Not exported', (e as Error).message);
    }
  };
  const exportRide = (r: RideSummary) =>
    Alert.alert('Export potholes', 'CSV opens in Excel or Sheets. GeoJSON opens in map software and leaves out potholes without GPS.', [
      { text: 'CSV', onPress: () => void share(r, 'csv') },
      { text: 'GeoJSON', onPress: () => void share(r, 'geojson') },
      { text: 'Cancel', style: 'cancel' },
    ]);

  const confirmDelete = (r: RideSummary) =>
    Alert.alert(
      `Delete the ${rideTime(r.name)} ride?`,
      'This removes its video, pothole photos and records from the phone. It cannot be undone.',
      [
        { text: 'Cancel', style: 'cancel' },
        {
          text: 'Delete',
          style: 'destructive',
          onPress: () =>
            deleteRide(r.folder)
              .then(() => reload())
              .catch((e: Error) => Alert.alert('Could not delete', e.message)),
        },
      ],
    );

  return (
    <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
      <DayPicker days={days} day={day} onChange={setDay} counts={counts} />

      {error ? <Text style={styles.error}>Could not read rides: {error}</Text> : null}

      <View style={styles.summary}>
        <Stat value={String(dayRides.length)} label={dayRides.length === 1 ? 'Ride' : 'Rides'} />
        <Stat value={String(potholes)} label="Potholes" tint={potholes ? color.danger : undefined} />
        <Stat value={formatDistance(metres)} label="Ridden (GPS)" />
      </View>

      <View style={styles.segment}>
        {(
          [
            ['rides', 'By ride'],
            ['priority', 'By priority'],
          ] as const
        ).map(([k, label]) => (
          <Pressable
            key={k}
            onPress={() => setView(k)}
            style={[styles.segItem, view === k && styles.segActive]}
            accessibilityRole="tab"
            accessibilityState={{ selected: view === k }}
          >
            <Text style={[styles.segText, view === k && styles.segTextActive]}>{label}</Text>
          </Pressable>
        ))}
      </View>

      {view === 'priority' ? (
        <Group
          title={`Priority · ${ranked.length} pothole${ranked.length === 1 ? '' : 's'}`}
          footer={`Main roads first, then secondary roads, local roads and gallis, and service lanes; within each, the potholes the app is surest about. Those seen only briefly come last. Size and depth are not part of it yet. ${ROADS_CREDIT}.`}
        >
          {details == null ? (
            <Row label="Loading…" />
          ) : ranked.length === 0 ? (
            <Row label="No pothole records on this day" />
          ) : (
            ranked.map(({ p, folder, road }, i) => (
              <PotholeRow
                key={`${folder}#${p.id}`}
                p={p}
                rank={i + 1}
                road={road}
                onPress={() => router.push({ pathname: '/history/pothole', params: { folder, id: String(p.id) } })}
              />
            ))
          )}
        </Group>
      ) : null}

      {view === 'rides' && dayRides.map((r) => {
        const d = details?.[r.folder];
        const facts = [
          formatMinutes(r.durationS),
          r.distanceM > 0 ? formatDistance(r.distanceM) : null,
          r.frameRate ? `${Math.round(r.frameRate)} fps` : null,
          r.vehicleName ?? null,
        ].filter(Boolean);
        return (
          <Group key={r.folder} title={`${rideTime(r.name)}${facts.length ? ` · ${facts.join(' · ')}` : ''}`}>
            {!r.hasPotholeRecords ? (
              <Row label="Recorded before pothole records" detail="Only the video and GPS track are saved for this ride." />
            ) : d == null ? (
              <Row label="Loading…" />
            ) : d.potholes.length === 0 ? (
              <Row label="No potholes found on this ride" />
            ) : (
              d.potholes
                .filter((p) => !isUnsure(p) || open[r.folder])
                .sort((a, b) => Number(isUnsure(a)) - Number(isUnsure(b)))
                .map((p) => (
                  <PotholeRow
                    key={p.id}
                    p={p}
                    onPress={() =>
                      router.push({ pathname: '/history/pothole', params: { folder: r.folder, id: String(p.id) } })
                    }
                  />
                ))
            )}
            {d?.potholes.some(isUnsure) ? (
              <Row
                icon="questionmark.circle"
                iconTint={color.textFaint}
                label={`${open[r.folder] ? 'Hide' : 'Show'} ${d.potholes.filter(isUnsure).length} to check`}
                detail="Seen only briefly. Often a shadow, stain or speed bump, but some are real."
                onPress={() => setOpen((o) => ({ ...o, [r.folder]: !o[r.folder] }))}
              />
            ) : null}
            <Row
              icon="map"
              iconTint={color.info}
              label="Show on map"
              detail={r.gpsFixes === 0 ? 'No GPS was recorded on this ride' : undefined}
              onPress={() => router.navigate({ pathname: '/map', params: { folder: r.folder, n: String(Date.now()) } })}
            />
            {d && d.potholes.length > 0 ? (
              <Row
                icon="square.and.arrow.up"
                iconTint={color.info}
                label="Export potholes"
                detail="CSV or GeoJSON file with position, priority, size, depth and material"
                onPress={() => exportRide(r)}
              />
            ) : null}
            {r.hasCleanVideo && r.potholes > 0 && r.hasDepths === false ? (
              <Row
                icon="ruler"
                iconTint={color.accent}
                label={
                  making?.folder === r.folder && making.job === 'depths'
                    ? `Measuring depths… ${Math.round(making.progress * 100)}%`
                    : 'Measure depths from the video'
                }
                detail={
                  making?.folder === r.folder && making.job === 'depths'
                    ? 'Keep the app open until it finishes'
                    : 'Test. Runs by itself after a ride, once the video with boxes is done.'
                }
                onPress={making ? undefined : () => measure(r)}
              />
            ) : null}
            {r.hasCleanVideo && !r.hasBoxedVideo ? (
              <Row
                icon="film"
                iconTint={color.accent}
                label={making?.folder === r.folder && making.job === 'video' ? `Making the video with boxes… ${Math.round(making.progress * 100)}%` : 'Make video with boxes'}
                detail={
                  making?.folder === r.folder && making.job === 'video'
                    ? 'Keep the app open until it finishes'
                    : 'Not made yet (it was interrupted or failed). The recording itself is safe.'
                }
                onPress={making ? undefined : () => remake(r)}
              />
            ) : null}
            <Row icon="trash" iconTint={color.danger} label="Delete ride" onPress={() => confirmDelete(r)} />
          </Group>
        );
      })}
    </ScrollView>
  );
}

function PotholeRow({
  p,
  onPress,
  rank,
  road,
}: {
  p: PotholeRecord;
  onPress: () => void;
  rank?: number;
  road?: RoadMatch;
}) {
  const { mix } = useSetup();
  const kg = repairFor(p, mix)?.massKg;
  return (
    <Pressable onPress={onPress} style={({ pressed }) => [styles.pRow, pressed && styles.pressed]}>
      {p.photoPath ? (
        <Image source={{ uri: `file://${p.photoPath}` }} style={styles.thumb} />
      ) : (
        <View style={[styles.thumb, styles.noThumb]}>
          <SymbolView name="photo" size={18} tintColor={color.textFaint} />
        </View>
      )}
      <View style={styles.pMain}>
        <Text style={styles.pTitle}>
          {rank != null ? `${rank}. ` : ''}
          {isUnsure(p) ? 'Check' : 'Pothole'} #{p.id}
        </Text>
        {road ? (
          <View style={styles.road}>
            <View style={[styles.roadDot, { backgroundColor: ROAD_COLOR[road.cls] }]} />
            <Text style={styles.roadText} numberOfLines={1}>
              {ROAD_PRIORITY[road.cls]} · {ROAD_LABEL[road.cls]}
              {road.name ? ` · ${road.name}` : ''}
            </Text>
          </View>
        ) : null}
        <Text style={styles.pDetail}>
          {videoTime(p.t_best)} in video · {Math.round(p.conf_best * 100)}% ·{' '}
          {p.lat != null && p.gps_accuracy_m != null ? `GPS ±${Math.round(p.gps_accuracy_m)} m` : 'no GPS'}
          {p.depth && !p.depth.issue && p.depth.deep_cm != null
            ? p.depth.deep_cm < 1.5
              ? ' · nearly flat'
              : ` · ≈${Math.round(p.depth.deep_cm)} cm deep`
            : ''}
          {kg != null ? ` · ≈${formatKg(kg)}` : ''}
        </Text>
      </View>
      <SymbolView name="chevron.right" size={13} tintColor={color.textFaint} weight="semibold" />
    </Pressable>
  );
}

function Stat({ value, label, tint }: { value: string; label: string; tint?: string }) {
  return (
    <View style={styles.stat}>
      <Text style={[styles.statValue, tint ? { color: tint } : null]}>{value}</Text>
      <Text style={styles.statLabel}>{label}</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  center: { textAlign: 'center' },
  error: { ...type.footnote, color: color.danger },
  summary: { flexDirection: 'row', gap: space.sm },
  stat: { flex: 1, backgroundColor: color.surface, borderRadius: radius.lg, padding: space.md, gap: 2 },
  statValue: { fontFamily: font.mono, fontSize: 22, color: color.text, fontVariant: ['tabular-nums'] },
  statLabel: { ...type.label, color: color.textMuted },
  pRow: { flexDirection: 'row', alignItems: 'center', gap: space.md, paddingHorizontal: space.lg, paddingVertical: space.sm },
  pressed: { backgroundColor: color.surfaceRaised },
  thumb: { width: 56, height: 56, borderRadius: radius.md, backgroundColor: color.surfaceRaised },
  noThumb: { alignItems: 'center', justifyContent: 'center' },
  pMain: { flex: 1, gap: 2 },
  pTitle: { ...type.body, color: color.text },
  pDetail: { ...type.footnote, color: color.textMuted },
  road: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  roadDot: { width: 8, height: 8, borderRadius: 4 },
  roadText: { ...type.footnote, color: color.text, flexShrink: 1 },
  segment: { flexDirection: 'row', backgroundColor: color.surface, borderRadius: radius.md, padding: 3 },
  segItem: { flex: 1, paddingVertical: 8, borderRadius: radius.sm, alignItems: 'center' },
  segActive: { backgroundColor: color.surfaceRaised },
  segText: { ...type.footnote, color: color.textMuted },
  segTextActive: { color: color.text, fontWeight: '600' },
});
