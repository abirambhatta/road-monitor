import { router, Stack, useLocalSearchParams } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { useEffect, useMemo, useState } from 'react';
import { ActionSheetIOS, Alert, FlatList, Pressable, Share, StyleSheet, Text, View } from 'react-native';
import type { SFSymbol } from 'sf-symbols-typescript';

import { deleteRide, writeExport } from '../../../modules/road-detector';
import { ListRow, PotholeRow, Segment, Stat, Stats } from '../../components/rideList';
import { EmptyState, Group, Row, ui, useContentStyle } from '../../components/ui';
import { toCsv, toGeoJson } from '../../domain/export';
import { DAMAGE, heightDoubt, isUnsure, rankPotholes, recordsOf, type Damage } from '../../domain/priority';
import { ROADS_CREDIT } from '../../domain/roads';
import { jobLabel, startRideJob, useRideJobs } from '../../state/rideJobs';
import { dayLabel, formatDistance, formatMinutes, rideDay, rideTime, useRideDays, useRideDetails } from '../../state/rides';
import { useSetup } from '../../state/setup';
import { color, radius, space, type } from '../../theme';

const ORDERS = [
  ['ride', 'In ride order'],
  ['priority', 'By priority'],
] as const;

/** One ride: its totals, what can be done with it, and its potholes. */
export default function RideScreen() {
  const { folder } = useLocalSearchParams<{ folder: string }>();
  const content = useContentStyle();
  const { rides, error, reload } = useRideDays();
  const { mix } = useSetup();
  const { job, done } = useRideJobs();
  const [order, setOrder] = useState<'ride' | 'priority'>('ride');
  const [showBrief, setShowBrief] = useState(false);
  const [kind, setKind] = useState<Damage>('potholes');

  useEffect(() => (done > 0 ? reload() : undefined), [done, reload]);

  const r = rides?.find((x) => x.folder === folder);
  const one = useMemo(() => (r ? [r] : []), [r]);
  const { details, error: readError } = useRideDetails(one);
  const d = r ? details?.[r.folder] : undefined;
  const ranked = useMemo(() => {
    const all = rankPotholes(recordsOf(d, kind).map((p) => ({ p, folder })));
    return order === 'priority' ? all : all.sort((a, b) => Number(isUnsure(a.p)) - Number(isUnsure(b.p)) || a.p.t_best - b.p.t_best);
  }, [d, folder, order, kind]);

  if (!r) {
    return (
      <View style={ui.screen}>
        <Stack.Screen options={{ title: 'Ride' }} />
        {rides || error ? (
          <EmptyState symbol="questionmark.circle" title="This ride isn't on the phone">
            {error ? <Text style={ui.footnote}>{error}</Text> : null}
          </EmptyState>
        ) : null}
      </View>
    );
  }

  const brief = ranked.filter((x) => isUnsure(x.p)).length;
  const list = showBrief ? ranked : ranked.filter((x) => !isUnsure(x.p));
  const sure = (k: Damage) => recordsOf(d, k).filter((p) => !isUnsure(p)).length;
  const kinds = DAMAGE.map(([k, label]) => [k, `${label} ${sure(k)}`] as const);
  const doubt = heightDoubt(d);
  const mine = job?.folder === r.folder ? job : null;
  const needsDepths = r.hasCleanVideo && r.potholes > 0 && r.hasDepths === false;
  const needsVideo = r.hasCleanVideo && !r.hasBoxedVideo;

  const share = async (kind: 'csv' | 'geojson') => {
    if (!d) return;
    try {
      const path = await writeExport(r.folder, `potholes_${r.name}.${kind}`, kind === 'csv' ? toCsv(d, mix) : toGeoJson(d, mix));
      if (path) await Share.share({ url: `file://${encodeURI(path)}` });
      else Alert.alert('Not exported', 'This build of the app cannot save exports.');
    } catch (e) {
      Alert.alert('Not exported', (e as Error).message);
    }
  };
  const exportRide = () =>
    Alert.alert('Export potholes', 'CSV opens in Excel or Sheets. GeoJSON opens in map software and leaves out potholes without GPS.', [
      { text: 'CSV', onPress: () => void share('csv') },
      { text: 'GeoJSON', onPress: () => void share('geojson') },
      { text: 'Cancel', style: 'cancel' },
    ]);
  const confirmDelete = () =>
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
              .then(() => router.back())
              .catch((e: Error) => Alert.alert('Could not delete', e.message)),
        },
      ],
    );
  const more = () =>
    ActionSheetIOS.showActionSheetWithOptions(
      {
        title: `${rideTime(r.name)} ride`,
        message: [r.vehicleName, r.frameRate ? `${Math.round(r.frameRate)} frames per second` : null].filter(Boolean).join(' · ') || undefined,
        options: ['Delete ride…', 'Cancel'],
        destructiveButtonIndex: 0,
        cancelButtonIndex: 1,
        // Not while its video is being read.
        disabledButtonIndices: mine ? [0] : [],
        userInterfaceStyle: 'dark',
      },
      (i) => {
        if (i === 0) confirmDelete();
      },
    );

  const head = (
    <View style={styles.head}>
      <Stats>
        <Stat value={!r.hasPotholeRecords ? '-' : d ? String(sure('potholes')) : '…'} label="Potholes" />
        <Stat value={r.distanceM > 0 ? formatDistance(r.distanceM) : '-'} label="Ridden (GPS)" />
        <Stat value={formatMinutes(r.durationS) ?? '-'} label="Time" />
      </Stats>

      <View style={styles.actions}>
        <Action
          symbol="map"
          label="Map"
          disabled={r.gpsFixes === 0}
          onPress={() => router.navigate({ pathname: '/map', params: { folder: r.folder, n: String(Date.now()) } })}
        />
        <Action symbol="square.and.arrow.up" label="Export" disabled={!d || d.potholes.length === 0} onPress={exportRide} />
        <Action symbol="ellipsis" label="More" onPress={more} />
      </View>
      {r.gpsFixes === 0 ? <Text style={ui.footnote}>No GPS was recorded on this ride, so it has no map.</Text> : null}
      {readError ? <Text style={styles.error}>Could not read this ride: {readError}</Text> : null}

      {needsDepths || needsVideo ? (
        <Group title="Not finished">
          {needsDepths ? (
            <Row
              icon="ruler"
              iconTint={color.accent}
              label={mine?.kind === 'depths' ? jobLabel(mine) : 'Measure depths from the video'}
              detail={
                mine?.kind === 'depths'
                  ? 'Keep the app open until it finishes'
                  : 'Test. Runs by itself after a ride, once the video with boxes is done.'
              }
              onPress={job ? undefined : () => startRideJob(r.folder, 'depths')}
            />
          ) : null}
          {needsVideo ? (
            <Row
              icon="film"
              iconTint={color.accent}
              label={mine?.kind === 'video' ? jobLabel(mine) : 'Make video with boxes'}
              detail={
                mine?.kind === 'video'
                  ? 'Keep the app open until it finishes'
                  : 'Not made yet (it was interrupted or failed). The recording itself is safe.'
              }
              onPress={job ? undefined : () => startRideJob(r.folder, 'video')}
            />
          ) : null}
        </Group>
      ) : null}

      {doubt ? (
        <Group footer="Rough check from the video and the GPS speed. Sizes and depths grow with the height, so measure it again on the Vehicles tab if you are not sure of it.">
          <Row
            icon="exclamationmark.triangle"
            iconTint={color.accent}
            label="The camera height may be wrong"
            detail={`The ride looks like about ${Math.round(doubt.gpsCm)} cm; ${Math.round(doubt.usedCm)} cm was used`}
          />
        </Group>
      ) : null}

      {d?.others?.length ? <Segment options={kinds} value={kind} onChange={setKind} /> : null}
      {ranked.length > 1 ? <Segment options={ORDERS} value={order} onChange={setOrder} /> : null}
    </View>
  );

  return (
    <>
      <Stack.Screen options={{ title: `${rideTime(r.name)} · ${dayLabel(rideDay(r.name), false)}` }} />
      <FlatList
        style={ui.screen}
        contentContainerStyle={[content, styles.list]}
        contentInsetAdjustmentBehavior="automatic"
        ListHeaderComponent={head}
        data={list}
        keyExtractor={({ p }) => String(p.id)}
        renderItem={({ item: { p, road }, index }) => (
          <ListRow first={index === 0} last={index === list.length - 1}>
            <PotholeRow
              p={p}
              rank={order === 'priority' ? index + 1 : undefined}
              road={order === 'priority' ? road : undefined}
              onPress={() => router.push({ pathname: '/history/pothole', params: { folder: r.folder, id: String(p.id) } })}
            />
          </ListRow>
        )}
        ListEmptyComponent={
          <Text style={[ui.body, styles.center]}>
            {!r.hasPotholeRecords
              ? 'Recorded before pothole records: only the video and any GPS track are saved.'
              : readError
                ? ''
                : !d
                  ? 'Loading…'
                  : brief
                    ? 'Nothing the app is sure about'
                    : `No ${kind} found on this ride`}
          </Text>
        }
        ListFooterComponent={
          <View style={styles.foot}>
            {brief ? (
              <Group footer="Seen only briefly, or the app was not confident. Often a stain, cloth or shadow, but some are real.">
                <Row
                  icon="questionmark.circle"
                  iconTint={color.textFaint}
                  label={`${showBrief ? 'Hide' : 'Show'} ${brief} to check`}
                  onPress={() => setShowBrief((v) => !v)}
                />
              </Group>
            ) : null}
            {order === 'priority' ? (
              <Text style={ui.footnote}>
                Main roads first; within each road type, the potholes the app is surest about. Size and depth are not part of
                it yet. {ROADS_CREDIT}.
              </Text>
            ) : null}
          </View>
        }
      />
    </>
  );
}

function Action({ symbol, label, onPress, disabled }: { symbol: SFSymbol; label: string; onPress: () => void; disabled?: boolean }) {
  return (
    <Pressable
      onPress={onPress}
      disabled={disabled}
      accessibilityRole="button"
      accessibilityLabel={label}
      accessibilityState={{ disabled: !!disabled }}
      style={({ pressed }) => [styles.action, pressed && styles.actionPressed, disabled && styles.actionOff]}
    >
      <SymbolView name={symbol} size={18} tintColor={color.accent} weight="medium" />
      <Text style={styles.actionText}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  center: { textAlign: 'center' },
  error: { ...type.footnote, color: color.danger },
  list: { gap: 0 },
  head: { gap: space.md, paddingBottom: space.lg },
  foot: { gap: space.lg, paddingTop: space.lg },
  actions: { flexDirection: 'row', gap: space.sm },
  action: {
    flex: 1,
    minHeight: 52,
    borderRadius: radius.lg,
    backgroundColor: color.surface,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: space.sm,
  },
  actionPressed: { backgroundColor: color.surfaceRaised },
  actionOff: { opacity: 0.4 },
  actionText: { ...type.body, color: color.text },
});
