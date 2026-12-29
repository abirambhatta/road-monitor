import * as Haptics from 'expo-haptics';
import { router } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { useEffect, useRef, useState } from 'react';
import { ActionSheetIOS, Alert, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';

import { isLidarApp, isLidarSupported, readTilt, type TiltReading } from '../../../modules/road-detector';
import { Group, Row, ui, useContentStyle, VEHICLE_SYMBOL } from '../../components/ui';
import type { MountPosition } from '../../domain/types';
import {
  activeVehicle,
  addVehicle,
  isCalibrated,
  removeVehicle,
  setHeight,
  updateSetup,
  updateVehicle,
  useSetup,
  type Vehicle,
} from '../../state/setup';
import { color, font, radius, space, type } from '../../theme';

const MOUNTS: { key: MountPosition; label: string }[] = [
  { key: 'handlebar', label: 'Handlebar' },
  { key: 'dashboard', label: 'Dashboard' },
  { key: 'windscreen', label: 'Windscreen' },
  { key: 'roof', label: 'Roof' },
  { key: 'bumper', label: 'Bumper' },
];
const KINDS: { key: Vehicle['vehicle']; label: string }[] = [
  { key: 'motorbike', label: 'Motorbike / scooter' },
  { key: 'car', label: 'Car' },
  { key: 'bus', label: 'Bus' },
  { key: 'truck', label: 'Truck' },
];
const canUseLidar = !isLidarApp() && isLidarSupported();
const signed = (d: number) => `${d >= 0 ? '+' : ''}${d.toFixed(0)}°`;
const mountLabel = (m: MountPosition) => MOUNTS.find((x) => x.key === m)?.label ?? m;
const kindLabel = (k: Vehicle['vehicle']) => KINDS.find((x) => x.key === k)?.label ?? k;

function pick<T extends string>(title: string, options: { key: T; label: string }[], done: (k: T) => void) {
  ActionSheetIOS.showActionSheetWithOptions(
    { title, options: [...options.map((o) => o.label), 'Cancel'], cancelButtonIndex: options.length },
    (i) => {
      if (i < options.length) done(options[i].key);
    },
  );
}

function askNewVehicle() {
  pick('What kind of vehicle?', KINDS, (kind) =>
    Alert.prompt('Vehicle name', 'For example "My scooter".', (name) => {
      const n = name?.trim();
      if (!n) return;
      pick('Where is the phone mounted?', MOUNTS, (mount) => addVehicle({ name: n, vehicle: kind, mount }));
    }),
  );
}

type TiltState =
  | { kind: 'idle' }
  | { kind: 'countdown'; left: number }
  | { kind: 'reading' }
  | { kind: 'done'; reading: TiltReading | null; saved: boolean; problem?: string };

/** Vehicles and the mount calibration: camera height (LiDAR or tape) + tilt from the motion sensors. */
export default function VehiclesScreen() {
  const content = useContentStyle();
  const setup = useSetup();
  const active = activeVehicle(setup);
  const [tilt, setTilt] = useState<TiltState>({ kind: 'idle' });
  const timer = useRef<ReturnType<typeof setInterval> | null>(null);

  useEffect(() => () => {
    if (timer.current) clearInterval(timer.current);
  }, []);

  const startTilt = (v: Vehicle) => {
    if (tilt.kind === 'countdown' || tilt.kind === 'reading') return;
    // 3 s to let go of the phone after tapping, then 2 s of readings.
    let left = 3;
    setTilt({ kind: 'countdown', left });
    timer.current = setInterval(() => {
      left -= 1;
      if (left > 0) {
        setTilt({ kind: 'countdown', left });
        return;
      }
      if (timer.current) clearInterval(timer.current);
      setTilt({ kind: 'reading' });
      readTilt(2)
        .then((r) => {
          let problem: string | undefined;
          if (!r) problem = 'The motion sensors are not available in this build.';
          else if (!r.ok) problem = r.error;
          else if (r.holding === 'portrait') problem = 'The phone is upright. Mount it sideways (landscape) as when riding.';
          else if (r.spreadDeg > 2) problem = `The phone moved while reading (${r.spreadDeg}°). Keep the vehicle still and try again.`;
          const saved = problem == null && r != null && r.ok;
          if (saved && r && r.ok) {
            updateVehicle(v.id, { tiltDownDeg: r.tiltDownDeg, leanDeg: r.leanDeg, tiltReadAt: new Date().toISOString() });
            Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
          } else {
            Haptics.notificationAsync(Haptics.NotificationFeedbackType.Warning);
          }
          setTilt({ kind: 'done', reading: r, saved, problem });
        })
        .catch((e: Error) => setTilt({ kind: 'done', reading: null, saved: false, problem: e.message }));
    }, 1000);
  };

  const askHeight = (v: Vehicle) =>
    Alert.prompt(
      'Camera height',
      'Measure with a tape from the road straight up to the centre of the camera lens, with the rider on, in centimetres.',
      (text) => {
        const n = Number(text?.replace(',', '.'));
        if (text?.trim() && Number.isFinite(n) && n > 10 && n < 500) setHeight(v.id, n, 'tape');
        else if (text?.trim()) Alert.alert('Not saved', 'Enter a height between 10 and 500 cm.');
      },
      'plain-text',
      v.heightCm != null ? String(v.heightCm) : '',
      'decimal-pad',
    );

  const vehicleMenu = (v: Vehicle) =>
    ActionSheetIOS.showActionSheetWithOptions(
      { title: v.name, options: ['Rename', 'Delete', 'Cancel'], destructiveButtonIndex: 1, cancelButtonIndex: 2 },
      (i) => {
        if (i === 0)
          Alert.prompt('Rename', undefined, (t) => t?.trim() && updateVehicle(v.id, { name: t.trim() }), 'plain-text', v.name);
        if (i === 1)
          Alert.alert(`Delete ${v.name}?`, 'Its calibration is removed. Saved rides keep their copy.', [
            { text: 'Cancel', style: 'cancel' },
            { text: 'Delete', style: 'destructive', onPress: () => removeVehicle(v.id) },
          ]);
      },
    );

  return (
    <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
      <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.cards}>
        {setup.vehicles.map((v) => {
          const selected = v.id === active?.id;
          return (
            <Pressable
              key={v.id}
              onPress={() => updateSetup((s) => ({ ...s, activeId: v.id }))}
              onLongPress={() => vehicleMenu(v)}
              style={[styles.card, selected && styles.cardSelected]}
              accessibilityRole="radio"
              accessibilityState={{ selected }}
              accessibilityHint="Long press to rename or delete"
            >
              <SymbolView name={VEHICLE_SYMBOL[v.vehicle]} size={26} tintColor={selected ? color.accent : color.textMuted} />
              <Text style={styles.cardTitle} numberOfLines={1}>
                {v.name}
              </Text>
              <Text style={[styles.cardSub, isCalibrated(v) && { color: color.ok }]}>
                {isCalibrated(v) ? 'Calibrated' : 'Not calibrated'}
              </Text>
            </Pressable>
          );
        })}
        <Pressable onPress={askNewVehicle} style={[styles.card, styles.addCard]} accessibilityLabel="Add vehicle">
          <SymbolView name="plus" size={24} tintColor={color.accent} />
          <Text style={[styles.cardTitle, { color: color.accent }]}>Add vehicle</Text>
        </Pressable>
      </ScrollView>

      {active ? (
        <>
          <Group title={`${active.name} · mount`} footer="Long-press a vehicle above to rename or delete it. The one selected is saved with each ride.">
            <Row
              icon={VEHICLE_SYMBOL[active.vehicle]}
              iconTint="#5E5CE6"
              label="Vehicle"
              value={kindLabel(active.vehicle)}
              onPress={() => pick('What kind of vehicle?', KINDS, (k) => updateVehicle(active.id, { vehicle: k }))}
            />
            <Row
              icon="iphone.landscape"
              iconTint="#5E5CE6"
              label="Mount position"
              value={mountLabel(active.mount)}
              onPress={() => pick('Where is the phone mounted?', MOUNTS, (m) => updateVehicle(active.id, { mount: m }))}
            />
          </Group>

          <Group
            title="Calibration"
            footer="Do this parked on a flat road, sitting on it as when riding, with the phone in its mount. The LiDAR reading has not been checked against a tape yet: do both once and compare."
          >
            {active.heightDue ? (
              <Row
                icon="exclamationmark.triangle"
                iconTint={color.accent}
                label="Measure the height again"
                detail={`The mount moved on ${new Date(active.heightDue.at).toLocaleDateString()}: tilt ${signed(active.heightDue.tiltDeg)}, lean ${signed(active.heightDue.leanDeg)}`}
              />
            ) : null}
            <Row
              icon="arrow.up.and.down"
              iconTint="#0A84FF"
              label="1. Camera height"
              detail={
                active.heightCm == null
                  ? 'Road to lens: type it from a tape'
                  : active.heightFrom
                    ? `${active.heightFrom}${active.heightAt ? `, ${new Date(active.heightAt).toLocaleDateString()}` : ''} · tap to type it from a tape`
                    : 'Saved by an older version: measure it again'
              }
              value={active.heightCm != null ? `${active.heightCm} cm` : 'Set'}
              onPress={() => askHeight(active)}
            />
            {canUseLidar ? (
              <Row
                icon="ruler"
                iconTint="#0A84FF"
                label="Measure height with LiDAR"
                detail="Opens the camera; also reads the tilt"
                onPress={() => router.navigate('/?height=1')}
              />
            ) : null}
            <Row
              icon="angle"
              iconTint="#FF9F0A"
              label="2. Camera tilt"
              detail={
                active.tiltReadAt
                  ? `Read ${new Date(active.tiltReadAt).toLocaleDateString()} · lean ${Math.abs(active.leanDeg ?? 0).toFixed(1)}°`
                  : 'From the motion sensors'
              }
              value={active.tiltDownDeg != null ? `${active.tiltDownDeg.toFixed(1)}° down` : 'Not read'}
            />
            <Row
              icon="camera.aperture"
              iconTint="#30D158"
              label="Lens field of view"
              detail="Saved from the camera with every ride"
              value="Automatic"
            />
          </Group>

          <TiltPanel state={tilt} onStart={() => startTilt(active)} />

          <Group
            title="3. A4 sheet check"
            footer="Checks the saved height on a real object. The height is only replaced if you choose the fitted one. Lay an A4 sheet flat on the road about 2–4 m ahead, long side pointing straight ahead. The camera opens; take the photo with the phone in its mount. The app finds the sheet's corners; correct them if needed."
          >
            <Row
              icon="doc.viewfinder"
              iconTint="#BF5AF2"
              label={active.a4 ? 'Check again' : 'Start the check'}
              detail={
                active.a4
                  ? active.a4.longCm != null && active.a4.shortCm != null
                    ? `Last ${new Date(active.a4.at).toLocaleDateString()}: ${active.a4.longCm.toFixed(1)} × ${active.a4.shortCm.toFixed(1)} cm (true 29.7 × 21.0)`
                    : `Last ${new Date(active.a4.at).toLocaleDateString()}: fitted only (no saved height)`
                  : 'Works without a saved height too'
              }
              onPress={() => router.navigate('/?a4=1')}
            />
            {active.a4 && active.a4.fitHeightCm != null ? (
              <Row
                icon="slider.horizontal.3"
                iconTint="#BF5AF2"
                label="Fitted from the sheet"
                value={`${active.a4.fitHeightCm.toFixed(1)} cm · tilt ${(active.a4.fitTiltOffsetDeg ?? 0) >= 0 ? '+' : ''}${(active.a4.fitTiltOffsetDeg ?? 0).toFixed(1)}°`}
              />
            ) : null}
          </Group>
        </>
      ) : (
        <Text style={[ui.body, styles.center]}>
          Add the vehicle you ride. Its camera height and tilt let the app turn pixels into centimetres later.
        </Text>
      )}
    </ScrollView>
  );
}

function TiltPanel({ state, onStart }: { state: TiltState; onStart: () => void }) {
  const busy = state.kind === 'countdown' || state.kind === 'reading';
  return (
    <View style={styles.tiltPanel}>
      <Pressable
        onPress={onStart}
        disabled={busy}
        style={({ pressed }) => [styles.tiltButton, (pressed || busy) && styles.tiltButtonDown]}
        accessibilityLabel="Read camera tilt"
      >
        <Text style={styles.tiltButtonText}>
          {state.kind === 'countdown'
            ? `Let go of the phone… ${state.left}`
            : state.kind === 'reading'
              ? 'Reading… keep still'
              : 'Read camera tilt'}
        </Text>
      </Pressable>
      {state.kind === 'done' ? (
        state.problem ? (
          <Text style={[styles.tiltMsg, { color: color.danger }]}>{state.problem}</Text>
        ) : state.reading && state.reading.ok ? (
          <Text style={styles.tiltMsg}>
            Saved: <Text style={styles.mono}>{state.reading.tiltDownDeg.toFixed(1)}°</Text> down, lean{' '}
            <Text style={styles.mono}>{Math.abs(state.reading.leanDeg).toFixed(1)}°</Text>, held {state.reading.holding}.
          </Text>
        ) : null
      ) : (
        <Text style={styles.tiltMsg}>Tap, then let go: it waits 3 s and averages 2 s of readings.</Text>
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  center: { textAlign: 'center' },
  cards: { gap: space.sm },
  card: {
    width: 128,
    backgroundColor: color.surface,
    borderRadius: radius.lg,
    padding: space.md,
    gap: space.xs,
    borderWidth: 1.5,
    borderColor: 'transparent',
  },
  cardSelected: { borderColor: color.accent },
  addCard: { alignItems: 'center', justifyContent: 'center', borderStyle: 'dashed', borderColor: color.line },
  cardTitle: { ...type.footnote, fontWeight: '600', color: color.text, marginTop: space.xs },
  cardSub: { ...type.caption, color: color.accent },
  tiltPanel: { gap: space.sm },
  tiltButton: { backgroundColor: color.accent, borderRadius: radius.lg, paddingVertical: 14, alignItems: 'center' },
  tiltButtonDown: { opacity: 0.7 },
  tiltButtonText: { ...type.headline, color: color.accentInk },
  tiltMsg: { ...type.footnote, color: color.textMuted, paddingHorizontal: space.sm },
  mono: { fontFamily: font.mono, color: color.text },
});
