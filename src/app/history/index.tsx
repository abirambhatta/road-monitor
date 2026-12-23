import { router } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { useEffect, useMemo, useState } from 'react';
import { FlatList, Pressable, ScrollView, SectionList, StyleSheet, Text, View } from 'react-native';

import type { RideSummary } from '../../../modules/road-detector';
import { DayPicker } from '../../components/DayPicker';
import { ListRow, PotholeRow, Segment, Stat, Stats } from '../../components/rideList';
import { EmptyState, ui, useContentStyle } from '../../components/ui';
import { rankPotholes } from '../../domain/priority';
import { ROADS_CREDIT } from '../../domain/roads';
import { jobLabel, useRideJobs, type RideJob } from '../../state/rideJobs';
import {
  dayHeading,
  formatDistance,
  formatMinutes,
  rideTime,
  sureCount,
  useRideDays,
  useRideDetails,
} from '../../state/rides';
import { color, font, radius, space, type } from '../../theme';

const VIEWS = [
  ['rides', 'Rides'],
  ['priority', 'By priority'],
] as const;
const NO_RIDES: RideSummary[] = [];

/**
 * History: every ride as one short row, newest first, under its day. A ride's potholes, photos and actions are on its
 * own page (`ride.tsx`), so a ride with many potholes no longer pushes the others out of sight.
 */
export default function HistoryScreen() {
  const content = useContentStyle();
  const { rides, days, byDay, counts, error, reload } = useRideDays();
  const { job, done } = useRideJobs();
  const [view, setView] = useState<'rides' | 'priority'>('rides');
  /** One day only, or null for all of them. */
  const [picked, setPicked] = useState<string | null>(null);
  const day = picked && byDay.has(picked) ? picked : null;

  // A finished video or depth run changes what the rides hold.
  useEffect(() => (done > 0 ? reload() : undefined), [done, reload]);

  const sections = useMemo(
    () => (day ? [day] : days).map((d) => ({ day: d, data: byDay.get(d) ?? [] })),
    [day, days, byDay],
  );
  const shown = useMemo(() => sections.flatMap((s) => s.data), [sections]);
  // The records are only read when the priority list is asked for.
  const { details, error: readError } = useRideDetails(view === 'priority' ? shown : NO_RIDES);
  const ranked = useMemo(
    () =>
      details
        ? rankPotholes(shown.flatMap((r) => (details[r.folder]?.potholes ?? []).map((p) => ({ p, folder: r.folder }))))
        : [],
    [details, shown],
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

  const problem = error ?? readError;
  const head = (
    <View style={styles.head}>
      <DayPicker days={days} day={day} onChange={setPicked} counts={counts} allLabel="All days" onClear={() => setPicked(null)} />
      {problem ? <Text style={styles.error}>Could not read rides: {problem}</Text> : null}
      <Stats>
        <Stat value={String(shown.length)} label={shown.length === 1 ? 'Ride' : 'Rides'} />
        <Stat value={String(shown.reduce((n, r) => n + sureCount(r), 0))} label="Potholes" />
        <Stat value={formatDistance(shown.reduce((n, r) => n + r.distanceM, 0))} label="Ridden (GPS)" />
      </Stats>
      <Segment options={VIEWS} value={view} onChange={setView} />
    </View>
  );

  if (view === 'priority') {
    return (
      <FlatList
        key="priority"
        style={ui.screen}
        contentContainerStyle={[content, styles.list]}
        contentInsetAdjustmentBehavior="automatic"
        ListHeaderComponent={head}
        data={ranked}
        keyExtractor={({ p, folder }) => `${folder}#${p.id}`}
        renderItem={({ item: { p, folder, road }, index }) => (
          <ListRow first={index === 0} last={index === ranked.length - 1}>
            <PotholeRow
              p={p}
              rank={index + 1}
              road={road}
              onPress={() => router.push({ pathname: '/history/pothole', params: { folder, id: String(p.id) } })}
            />
          </ListRow>
        )}
        ListEmptyComponent={
          <Text style={[ui.body, styles.center]}>{details || shown.length === 0 ? 'No pothole records here' : 'Loading…'}</Text>
        }
        ListFooterComponent={
          <Text style={styles.foot}>
            Main roads first, then secondary roads, local roads and gallis, and service lanes; within each, the potholes the
            app is surest about. Those seen only briefly come last. Size and depth are not part of it yet. {ROADS_CREDIT}.
          </Text>
        }
      />
    );
  }

  return (
    <SectionList
      key="rides"
      style={ui.screen}
      contentContainerStyle={[content, styles.list]}
      contentInsetAdjustmentBehavior="automatic"
      stickySectionHeadersEnabled={false}
      ListHeaderComponent={head}
      sections={sections}
      keyExtractor={(r) => r.folder}
      renderSectionHeader={({ section }) => (
        <View style={styles.day}>
          <Text style={styles.dayText}>{dayHeading(section.day)}</Text>
          <Text style={styles.daySum}>
            {section.data.length} ride{section.data.length === 1 ? '' : 's'}
          </Text>
        </View>
      )}
      renderItem={({ item, index, section }) => (
        <ListRow first={index === 0} last={index === section.data.length - 1}>
          <RideRow r={item} job={job?.folder === item.folder ? job : null} />
        </ListRow>
      )}
    />
  );
}

/** One ride: how many potholes, when, how far and how long. No photos: those are on the ride's page. */
function RideRow({ r, job }: { r: RideSummary; job: RideJob | null }) {
  const n = sureCount(r);
  const facts = [r.distanceM > 0 ? formatDistance(r.distanceM) : 'no GPS', formatMinutes(r.durationS), r.vehicleName].filter(Boolean);
  const found = !r.hasPotholeRecords ? 'Video only' : `${n} pothole${n === 1 ? '' : 's'}`;
  const note = job ? jobLabel(job) : r.toCheck ? `${r.toCheck} more to check` : null;
  return (
    <Pressable
      onPress={() => router.push({ pathname: '/history/ride', params: { folder: r.folder } })}
      style={({ pressed }) => [styles.ride, pressed && styles.pressed]}
      accessibilityRole="button"
      accessibilityLabel={[`Ride at ${rideTime(r.name)}`, found, ...facts, note].filter(Boolean).join(', ')}
    >
      <View style={[styles.badge, n > 0 && styles.badgeOn]}>
        {r.hasPotholeRecords ? (
          <Text style={[styles.badgeText, n > 0 && styles.badgeTextOn]}>{n}</Text>
        ) : (
          <SymbolView name="film" size={18} tintColor={color.textMuted} />
        )}
      </View>
      <View style={styles.rideMain}>
        <Text style={styles.rideTitle}>
          {rideTime(r.name)} <Text style={styles.rideFound}>· {found}</Text>
        </Text>
        <Text style={styles.rideFacts} numberOfLines={1}>
          {facts.join(' · ')}
        </Text>
        {note ? <Text style={[styles.rideNote, job && styles.rideJob]}>{note}</Text> : null}
      </View>
      <SymbolView name="chevron.right" size={13} tintColor={color.textFaint} weight="semibold" />
    </Pressable>
  );
}

const styles = StyleSheet.create({
  center: { textAlign: 'center' },
  error: { ...type.footnote, color: color.danger },
  // The rows touch each other, so the spacing sits in the header and the day titles.
  list: { gap: 0 },
  head: { gap: space.md, paddingBottom: space.lg },
  day: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'baseline',
    paddingHorizontal: space.xs,
    paddingTop: space.lg,
    paddingBottom: space.sm,
  },
  dayText: { ...type.headline, color: color.text },
  daySum: { ...type.footnote, color: color.textMuted },
  ride: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: space.md,
    minHeight: 68,
    paddingHorizontal: space.lg,
    paddingVertical: space.sm,
  },
  pressed: { backgroundColor: color.surfaceRaised },
  badge: {
    width: 44,
    height: 44,
    borderRadius: radius.md,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: color.surfaceRaised,
  },
  badgeOn: { backgroundColor: 'rgba(229,101,75,0.18)' },
  badgeText: { fontFamily: font.mono, fontSize: 18, color: color.textMuted, fontVariant: ['tabular-nums'] },
  badgeTextOn: { color: color.danger, fontWeight: '700' },
  rideMain: { flex: 1, gap: 1 },
  rideTitle: { ...type.headline, color: color.text },
  rideFound: { ...type.body, fontWeight: '400', color: color.text },
  rideFacts: { ...type.footnote, color: color.textMuted },
  rideNote: { ...type.footnote, color: color.textMuted },
  rideJob: { color: color.accent },
  foot: { ...type.footnote, color: color.textMuted, paddingHorizontal: space.lg, paddingTop: space.md },
});
