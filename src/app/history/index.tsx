import { router } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { Alert, Image, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';

import { deleteRide, type PotholeRecord, type RideSummary } from '../../../modules/road-detector';
import { DayPicker } from '../../components/DayPicker';
import { EmptyState, Group, Row, ui, useContentStyle } from '../../components/ui';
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

  const potholes = dayRides.reduce((n, r) => n + r.potholes, 0);
  const metres = dayRides.reduce((n, r) => n + r.distanceM, 0);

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

      {dayRides.map((r) => {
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
              d.potholes.map((p) => (
                <PotholeRow
                  key={p.id}
                  p={p}
                  onPress={() =>
                    router.push({ pathname: '/history/pothole', params: { folder: r.folder, id: String(p.id) } })
                  }
                />
              ))
            )}
            <Row
              icon="map"
              iconTint={color.info}
              label="Show on map"
              detail={r.gpsFixes === 0 ? 'No GPS was recorded on this ride' : undefined}
              onPress={() => router.navigate({ pathname: '/map', params: { folder: r.folder, n: String(Date.now()) } })}
            />
            <Row icon="trash" iconTint={color.danger} label="Delete ride" onPress={() => confirmDelete(r)} />
          </Group>
        );
      })}
    </ScrollView>
  );
}

function PotholeRow({ p, onPress }: { p: PotholeRecord; onPress: () => void }) {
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
        <Text style={styles.pTitle}>Pothole #{p.id}</Text>
        <Text style={styles.pDetail}>
          {videoTime(p.t_best)} in video · {Math.round(p.conf_best * 100)}% ·{' '}
          {p.lat != null && p.gps_accuracy_m != null ? `GPS ±${Math.round(p.gps_accuracy_m)} m` : 'no GPS'}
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
});
