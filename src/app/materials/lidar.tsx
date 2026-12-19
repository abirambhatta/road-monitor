import * as Haptics from 'expo-haptics';
import { activateKeepAwakeAsync, deactivateKeepAwake } from 'expo-keep-awake';
import { useFocusEffect } from 'expo-router';
import { useCallback, useRef, useState } from 'react';
import { Alert, Pressable, StyleSheet, Text, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { isLidarSupported, LidarScanView, type LidarScanHandle, type LidarStatus } from '../../../modules/road-detector';
import { color, font, radius, space, type } from '../../theme';

const KEEP_AWAKE_TAG = 'lidar-test';

/**
 * LiDAR depth test (experimental): can the iPhone's LiDAR measure a pothole's size and depth while the phone moves
 * slowly over it? Points on the picture: grey = level road, yellow → red = deeper below the road plane.
 * Measurements are written down against a tape check before anything is claimed.
 */
export default function LidarTest() {
  const insets = useSafeAreaInsets();
  const scan = useRef<LidarScanHandle>(null);
  const [focused, setFocused] = useState(false);
  const [status, setStatus] = useState<LidarStatus | null>(null);
  const [smoothed, setSmoothed] = useState(false);
  const supported = isLidarSupported();

  useFocusEffect(
    useCallback(() => {
      setFocused(true);
      activateKeepAwakeAsync(KEEP_AWAKE_TAG);
      return () => {
        setFocused(false);
        deactivateKeepAwake(KEEP_AWAKE_TAG);
      };
    }, []),
  );

  if (!LidarScanView || !supported) {
    return (
      <View style={[styles.fill, styles.center]}>
        <Text style={styles.message}>
          {LidarScanView ? 'This phone has no LiDAR scanner.' : 'This build has no LiDAR module.'}
        </Text>
      </View>
    );
  }

  const save = async () => {
    try {
      const path = await scan.current?.save(`holes: ${JSON.stringify(status?.holes ?? [])}`);
      Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
      Alert.alert('Saved', `${path ?? ''}\n\nOpen it in Files → On My iPhone → Road Monitor → LidarTests.`);
    } catch (e) {
      Alert.alert('Could not save', String(e));
    }
  };

  const holes = status?.holes ?? [];
  const tooFast = (status?.speedMs ?? 0) > 1.5;

  return (
    <View style={styles.fill}>
      {focused ? (
        <LidarScanView
          ref={scan}
          style={StyleSheet.absoluteFill}
          active={focused}
          smoothed={smoothed}
          onStatus={(e) => setStatus(e.nativeEvent)}
        />
      ) : null}

      <View style={[styles.panel, { top: insets.top + space.sm }]}>
        <Text style={styles.line}>
          Tracking: <Text style={status?.tracking === 'normal' ? styles.ok : styles.warn}>{status?.tracking ?? '…'}</Text>
          {'   '}Speed: <Text style={tooFast ? styles.warn : styles.ok}>{(status?.speedMs ?? 0).toFixed(1)} m/s</Text>
        </Text>
        <Text style={styles.small}>
          {status?.fps ?? 0} depth frames/s · {status?.points ?? 0} road points · {status?.cells ?? 0} cells mapped
          {status?.planeOk === false ? ' · no road plane yet' : ''}
          {status?.error ? ` · ${status.error}` : ''}
        </Text>
        {holes.length === 0 ? (
          <Text style={styles.small}>No hole found yet. Move slowly (walking pace) with the road in view.</Text>
        ) : (
          holes.map((h, i) => (
            <Text key={i} style={styles.hole}>
              {i + 1}. {h.lengthCm.toFixed(0)} × {h.widthCm.toFixed(0)} cm · depth max {h.maxDepthCm.toFixed(1)} / mean{' '}
              {h.meanDepthCm.toFixed(1)} cm · {h.volumeL.toFixed(1)} L · noise {h.noiseCm.toFixed(1)} cm ·{' '}
              {h.distanceM.toFixed(1)} m away
            </Text>
          ))
        )}
      </View>

      <View style={[styles.buttons, { bottom: insets.bottom + space.lg }]}>
        <Button label="Reset" onPress={() => scan.current?.reset()} />
        <Button label={smoothed ? 'Depth: smoothed' : 'Depth: raw'} onPress={() => setSmoothed((s) => !s)} />
        <Button label="Save" primary onPress={save} />
      </View>
    </View>
  );
}

function Button({ label, onPress, primary }: { label: string; onPress: () => void; primary?: boolean }) {
  return (
    <Pressable onPress={onPress} style={({ pressed }) => [styles.button, primary && styles.primary, pressed && styles.pressed]}>
      <Text style={[styles.buttonText, primary && styles.primaryText]}>{label}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1, backgroundColor: '#000' },
  center: { alignItems: 'center', justifyContent: 'center', padding: space.xl },
  message: { ...type.body, color: color.text, textAlign: 'center' },
  panel: {
    position: 'absolute',
    left: space.sm,
    right: space.sm,
    padding: space.md,
    borderRadius: radius.lg,
    backgroundColor: 'rgba(15,17,19,0.78)',
    gap: 4,
  },
  line: { ...type.footnote, color: color.text },
  small: { ...type.caption, color: color.textMuted },
  hole: { ...type.caption, color: color.text, fontFamily: font.mono },
  ok: { color: color.ok },
  warn: { color: color.danger },
  buttons: { position: 'absolute', left: space.lg, right: space.lg, flexDirection: 'row', gap: space.sm },
  button: {
    flex: 1,
    paddingVertical: space.md,
    borderRadius: radius.lg,
    backgroundColor: 'rgba(32,36,40,0.9)',
    alignItems: 'center',
  },
  primary: { backgroundColor: color.accent },
  pressed: { opacity: 0.7 },
  buttonText: { ...type.headline, color: color.text },
  primaryText: { color: color.accentInk },
});
