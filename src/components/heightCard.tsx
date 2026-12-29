import * as Haptics from 'expo-haptics';
import { useEffect, useState, type RefObject } from 'react';
import { StyleSheet, Text, View } from 'react-native';

import type { LidarHeight, LidarScanHandle } from '../../modules/road-detector';
import { setHeight, updateVehicle, type Vehicle } from '../state/setup';
import { color, space, type } from '../theme';
import { Glass, GlassButton } from './glass';

/** Time to let go of the phone and sit as when riding; the LiDAR also starts up meanwhile. */
const WAIT_S = 6;
const MEASURE_S = 4;

type Step = { kind: 'ready' } | { kind: 'wait'; left: number } | { kind: 'measuring' } | { kind: 'done'; result: LidarHeight };

/**
 * Measures the camera height with the LiDAR, parked, over the camera picture of the Inspect screen. `auto`: opened by
 * the app itself after a ride on which the mount clearly moved, so it starts without a tap. Nothing is saved until
 * the rider presses Use.
 */
export function HeightCard({
  lidar,
  vehicle,
  auto,
  onClose,
}: {
  lidar: RefObject<LidarScanHandle | null>;
  vehicle: Vehicle;
  auto: boolean;
  onClose: () => void;
}) {
  const [step, setStep] = useState<Step>(auto ? { kind: 'wait', left: WAIT_S } : { kind: 'ready' });

  useEffect(() => {
    if (step.kind === 'wait') {
      const t = setTimeout(
        () => setStep(step.left > 1 ? { kind: 'wait', left: step.left - 1 } : { kind: 'measuring' }),
        1000,
      );
      return () => clearTimeout(t);
    }
    if (step.kind !== 'measuring') return;
    let live = true;
    const run = lidar.current?.cameraHeight?.(MEASURE_S) ?? Promise.reject(new Error('This build cannot measure the height.'));
    run
      .catch((e: Error): LidarHeight => ({ ok: false, error: e.message }))
      .then((result) => {
        if (!live) return;
        Haptics.notificationAsync(
          result.ok ? Haptics.NotificationFeedbackType.Success : Haptics.NotificationFeedbackType.Warning,
        );
        setStep({ kind: 'done', result });
      });
    return () => {
      live = false;
    };
  }, [step, lidar]);

  const r = step.kind === 'done' ? step.result : null;
  const use = () => {
    if (!r?.ok) return;
    // The tilt read at the same moment becomes the new normal, so the moved-mount check starts afresh.
    setHeight(vehicle.id, r.heightCm, 'LiDAR', {
      tiltDownDeg: r.tiltDownDeg,
      leanDeg: r.leanDeg,
      tiltReadAt: new Date().toISOString(),
    });
    onClose();
  };
  const keep = () => {
    updateVehicle(vehicle.id, { heightDue: null });
    onClose();
  };
  const start = () => setStep({ kind: 'wait', left: WAIT_S });
  const old = vehicle.heightCm != null ? `${vehicle.heightCm} cm${vehicle.heightFrom ? ` (${vehicle.heightFrom})` : ''}` : null;

  return (
    <Glass style={styles.card}>
      <Text style={styles.title}>
        {r?.ok
          ? `${r.heightCm.toFixed(1)} cm`
          : step.kind === 'wait'
            ? `Hands off the phone… ${step.left}`
            : step.kind === 'measuring'
              ? 'Measuring… keep still'
              : r
                ? 'No height'
                : 'Camera height with LiDAR'}
      </Text>
      <Text style={styles.text}>
        {r?.ok
          ? `Tilt ${r.tiltDownDeg.toFixed(1)}° down. Readings between ${r.lowCm.toFixed(0)} and ${r.highCm.toFixed(0)} cm.${old ? ` Saved now: ${old}.` : ''}`
          : r
            ? r.error
            : step.kind === 'ready'
              ? 'Park on flat road, phone in its mount, and sit on it as when riding.'
              : `${auto ? 'The phone’s angle changed a lot on this ride, so the height is measured again. ' : ''}Stay parked and sit as when riding.`}
      </Text>
      <View style={styles.buttons}>
        {r?.ok ? <Button label="Use" strong onPress={use} /> : null}
        {step.kind === 'ready' ? <Button label="Measure" strong onPress={start} /> : null}
        {r ? <Button label="Again" onPress={start} /> : null}
        <Button label={r?.ok ? 'Keep the old one' : 'Close'} onPress={r?.ok ? keep : onClose} />
      </View>
    </Glass>
  );
}

function Button({ label, onPress, strong }: { label: string; onPress: () => void; strong?: boolean }) {
  return (
    <GlassButton onPress={onPress} style={styles.button} accessibilityLabel={label}>
      <Text style={[styles.buttonText, strong && { color: color.accent }]}>{label}</Text>
    </GlassButton>
  );
}

const styles = StyleSheet.create({
  card: { maxWidth: 340, padding: space.md, gap: space.sm, borderRadius: 16 },
  title: { ...type.headline, color: color.text, fontVariant: ['tabular-nums'] },
  text: { ...type.footnote, color: color.text },
  buttons: { flexDirection: 'row', gap: space.sm },
  button: { paddingHorizontal: space.lg, height: 40, borderRadius: 20, justifyContent: 'center' },
  buttonText: { ...type.footnote, fontWeight: '600', color: color.text },
});
