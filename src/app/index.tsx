import { CameraView, useCameraPermissions } from 'expo-camera';
import * as Haptics from 'expo-haptics';
import { activateKeepAwakeAsync, deactivateKeepAwake } from 'expo-keep-awake';
import * as Location from 'expo-location';
import { useFocusEffect } from 'expo-router';
import { Accelerometer } from 'expo-sensors';
import { SymbolView } from 'expo-symbols';
import type { SFSymbol } from 'sf-symbols-typescript';
import { useCallback, useEffect, useRef, useState } from 'react';
import { Animated, Linking, Pressable, StyleSheet, Text, useWindowDimensions, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { Glass, GlassButton, GlassGroup } from '../components/glass';
import { VEHICLE_SYMBOL } from '../components/ui';
import { ACTIVE_VEHICLE_ID, findVehicle } from '../data/demo';
import { distanceM, formatCoord, formatDuration } from '../domain/format';
import type { GeoPoint } from '../domain/types';
import { setRecording } from '../state/recording';
import { color, font, space, type } from '../theme';

type GpsState =
  | { kind: 'off' }
  | { kind: 'denied' }
  | { kind: 'searching' }
  | { kind: 'fix'; point: GeoPoint; speedKmh: number | null };

/** How long the recording controls stay on screen after the last tap. */
const HUD_TIMEOUT_MS = 4000;
const KEEP_AWAKE_TAG = 'inspection';
/** Room left for the portrait tab bar (it floats over the bottom edge). */
const TAB_BAR_ALLOWANCE = 64;

/** Which way the phone is turned: +90 = top of the phone to the left,
 *  -90 = top to the right. The app itself stays portrait (like the iOS Camera
 *  app); only the Inspect controls are drawn turned, so they read upright. */
type Side = 90 | -90;

function useLandscapeSide(active: boolean): Side {
  const [side, setSide] = useState<Side>(90);
  useEffect(() => {
    if (!active) return;
    Accelerometer.setUpdateInterval(300);
    // Gravity in g: x is about -1 when the top of the phone points left.
    const sub = Accelerometer.addListener(({ x, y }) => {
      if (Math.abs(x) > 0.6 && Math.abs(x) > Math.abs(y)) setSide(x < 0 ? 90 : -90);
    });
    return () => sub.remove();
  }, [active]);
  return side;
}

export default function InspectScreen() {
  const insets = useSafeAreaInsets();
  const window = useWindowDimensions();
  const [permission, requestPermission] = useCameraPermissions();
  const [focused, setFocused] = useState(true);
  const [inspecting, setInspecting] = useState(false);
  const [hudVisible, setHudVisible] = useState(true);
  const [elapsed, setElapsed] = useState(0);
  const [distance, setDistance] = useState(0);
  const [gps, setGps] = useState<GpsState>({ kind: 'off' });
  const lastPoint = useRef<GeoPoint | null>(null);
  const watcher = useRef<Location.LocationSubscription | null>(null);
  const hideTimer = useRef<ReturnType<typeof setTimeout> | null>(null);

  const side = useLandscapeSide(focused);
  const vehicle = findVehicle(ACTIVE_VEHICLE_ID);
  const showControls = !inspecting || hudVisible;

  // Only one camera preview may be active; unmount it when the tab loses focus.
  useFocusEffect(
    useCallback(() => {
      setFocused(true);
      return () => setFocused(false);
    }, []),
  );

  // Recording timer.
  useEffect(() => {
    if (!inspecting) return;
    const started = Date.now();
    const t = setInterval(() => setElapsed(Math.floor((Date.now() - started) / 1000)), 1000);
    return () => clearInterval(t);
  }, [inspecting]);

  // Hide the tab bar + status bar and keep the screen on while recording.
  useEffect(() => {
    setRecording(inspecting);
    if (inspecting) activateKeepAwakeAsync(KEEP_AWAKE_TAG);
    else deactivateKeepAwake(KEEP_AWAKE_TAG);
  }, [inspecting]);

  useEffect(
    () => () => {
      watcher.current?.remove();
      if (hideTimer.current) clearTimeout(hideTimer.current);
      setRecording(false);
      deactivateKeepAwake(KEEP_AWAKE_TAG);
    },
    [],
  );

  const scheduleHide = useCallback(() => {
    if (hideTimer.current) clearTimeout(hideTimer.current);
    hideTimer.current = setTimeout(() => setHudVisible(false), HUD_TIMEOUT_MS);
  }, []);

  /** Tap on the camera while recording: show the controls, or hide them early. */
  const onScreenTap = () => {
    if (!inspecting) return;
    if (hudVisible) {
      if (hideTimer.current) clearTimeout(hideTimer.current);
      setHudVisible(false);
    } else {
      setHudVisible(true);
      scheduleHide();
    }
  };

  const start = async () => {
    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Medium);
    setElapsed(0);
    setDistance(0);
    lastPoint.current = null;
    setInspecting(true);
    setHudVisible(true);
    scheduleHide();

    const { status } = await Location.requestForegroundPermissionsAsync();
    if (status !== 'granted') {
      setGps({ kind: 'denied' });
      return;
    }
    setGps({ kind: 'searching' });
    watcher.current = await Location.watchPositionAsync(
      { accuracy: Location.Accuracy.BestForNavigation, timeInterval: 1000, distanceInterval: 1 },
      (loc) => {
        const point: GeoPoint = {
          latitude: loc.coords.latitude,
          longitude: loc.coords.longitude,
          accuracyM: loc.coords.accuracy ?? undefined,
        };
        const speed = loc.coords.speed;
        setGps({ kind: 'fix', point, speedKmh: speed != null && speed >= 0 ? speed * 3.6 : null });
        // Only count distance from reasonably accurate fixes.
        if (lastPoint.current && (point.accuracyM ?? 99) <= 25) {
          setDistance((d) => d + distanceM(lastPoint.current as GeoPoint, point));
        }
        lastPoint.current = point;
      },
    );
  };

  const stop = () => {
    Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
    watcher.current?.remove();
    watcher.current = null;
    if (hideTimer.current) clearTimeout(hideTimer.current);
    setInspecting(false);
    setHudVisible(true);
    setGps({ kind: 'off' });
  };

  if (!permission) return <View style={styles.fill} />;

  if (!permission.granted) {
    return (
      <View style={[styles.fill, styles.gate, { paddingTop: insets.top + space.xxl }]}>
        <View style={styles.gateIcon}>
          <SymbolView name="camera.viewfinder" size={56} tintColor={color.accent} weight="light" />
        </View>
        <View style={styles.gateBody}>
          <Text style={styles.gateTitle}>Camera access</Text>
          <Text style={styles.gateText}>
            Road Monitor looks at the road through the camera to find potholes. Video stays on this phone.
          </Text>
          <Pressable
            style={({ pressed }) => [styles.primary, pressed && styles.pressed]}
            onPress={() => (permission.canAskAgain ? requestPermission() : Linking.openSettings())}
          >
            <Text style={styles.primaryText}>{permission.canAskAgain ? 'Allow camera' : 'Open Settings'}</Text>
          </Pressable>
        </View>
      </View>
    );
  }

  // The controls live on a landscape "stage" (screen height × width) turned
  // 90° inside the portrait screen. Map the portrait safe areas onto it: the
  // Dynamic Island (screen top) and the tab bar + home indicator (screen
  // bottom) end up on the stage's left/right edges.
  const screenBottom = insets.bottom + (inspecting ? 0 : TAB_BAR_ALLOWANCE);
  const edge =
    side === 90
      ? { left: insets.top, right: screenBottom, top: insets.right, bottom: insets.left }
      : { left: screenBottom, right: insets.top, top: insets.left, bottom: insets.right };
  const left = Math.max(edge.left, space.lg);
  const right = Math.max(edge.right, space.lg);
  const top = Math.max(edge.top, space.md);
  const bottom = Math.max(edge.bottom, space.md);
  const stage = {
    width: window.height,
    height: window.width,
    left: (window.width - window.height) / 2,
    top: (window.height - window.width) / 2,
    transform: [{ rotate: `${side}deg` }],
  };

  return (
    <View style={styles.fill}>
      {focused ? <CameraView style={StyleSheet.absoluteFill} facing="back" /> : null}

      {/* Tap anywhere on the camera to show / hide the recording controls */}
      <Pressable style={StyleSheet.absoluteFill} onPress={onScreenTap} accessible={false} />

      <View pointerEvents="box-none" style={[styles.stage, stage]}>
        <RoadGuide dim={inspecting && !hudVisible} />

        {/* Top row: REC + timer stay visible while recording; status chips hide with the controls */}
        <View pointerEvents="none" style={[styles.topRow, { top, left, right: right + 110 }]}>
          {inspecting ? (
            <Glass style={styles.pill} tint="rgba(229,101,75,0.18)">
              <RecDot />
              <Text style={styles.pillMono}>{formatDuration(elapsed)}</Text>
            </Glass>
          ) : null}
          {showControls ? (
            <GlassGroup style={styles.status} spacing={6}>
              <GpsChip gps={gps} />
              <Chip symbol="cpu" text="Model not loaded" dot={color.textFaint} />
              <Chip
                symbol={vehicle ? VEHICLE_SYMBOL[vehicle.vehicle] : 'questionmark'}
                text={`${vehicle?.name ?? 'No vehicle'}${vehicle && !vehicle.calibrated ? ' · not calibrated' : ''}`}
              />
            </GlassGroup>
          ) : null}
        </View>

        {showControls ? (
          <>
            {/* Record / stop: right edge, like the iOS Camera app in landscape */}
            <View style={[styles.rail, { right }]} pointerEvents="box-none">
              <GlassButton
                onPress={inspecting ? stop : start}
                style={styles.recordOuter}
                accessibilityLabel={inspecting ? 'Stop inspection' : 'Start inspection'}
              >
                <View style={inspecting ? styles.stopInner : styles.recordInner} />
              </GlassButton>
              <Text style={styles.railLabel}>{inspecting ? 'Stop' : 'Start'}</Text>
            </View>

            {inspecting ? (
              /* Live readouts */
              <View pointerEvents="none" style={[styles.anchor, { left, bottom }]}>
                <Glass style={styles.readouts}>
                  <View style={styles.readoutRow}>
                    <Readout label="Distance" value={`${(distance / 1000).toFixed(2)} km`} />
                    <Readout
                      label="Speed"
                      value={gps.kind === 'fix' && gps.speedKmh != null ? `${Math.round(gps.speedKmh)} km/h` : '— km/h'}
                    />
                    <Readout label="Found" value="0" />
                  </View>
                  <Text style={styles.coords} numberOfLines={1}>
                    {gps.kind === 'fix'
                      ? `${formatCoord(gps.point)}${gps.point.accuracyM != null ? `  ±${Math.round(gps.point.accuracyM)} m` : ''}`
                      : gps.kind === 'searching'
                        ? 'Waiting for GPS fix…'
                        : 'No location access: detections will have no coordinates'}
                  </Text>
                </Glass>
              </View>
            ) : (
              /* Idle hint */
              <View pointerEvents="none" style={[styles.anchor, { left, bottom }]}>
                <Glass style={styles.hint}>
                  <SymbolView name="iphone.landscape" size={16} tintColor={color.textMuted} />
                  <Text style={styles.hintText}>
                    Mount in landscape · road in the frame · preview only, no model yet
                  </Text>
                </Glass>
              </View>
            )}

            {inspecting ? (
              <Text pointerEvents="none" style={[styles.tapHint, { right, bottom }]}>
                Tap the screen to hide controls
              </Text>
            ) : null}
          </>
        ) : null}
      </View>
    </View>
  );
}

/** Corner marks for the area the detector will look at. */
function RoadGuide({ dim }: { dim: boolean }) {
  return (
    <View pointerEvents="none" style={[styles.roi, dim && styles.roiDim]}>
      <View style={[styles.corner, styles.tl]} />
      <View style={[styles.corner, styles.tr]} />
      <View style={[styles.corner, styles.bl]} />
      <View style={[styles.corner, styles.br]} />
    </View>
  );
}

function RecDot() {
  const [pulse] = useState(() => new Animated.Value(1));
  useEffect(() => {
    const loop = Animated.loop(
      Animated.sequence([
        Animated.timing(pulse, { toValue: 0.25, duration: 700, useNativeDriver: true }),
        Animated.timing(pulse, { toValue: 1, duration: 700, useNativeDriver: true }),
      ]),
    );
    loop.start();
    return () => loop.stop();
  }, [pulse]);
  return <Animated.View style={[styles.recDot, { opacity: pulse }]} />;
}

function Chip({ symbol, text, dot }: { symbol: SFSymbol; text: string; dot?: string }) {
  return (
    <Glass style={styles.pill}>
      {dot ? <View style={[styles.pillDot, { backgroundColor: dot }]} /> : null}
      <SymbolView name={symbol} size={13} tintColor={color.textMuted} weight="medium" />
      <Text style={styles.pillText}>{text}</Text>
    </Glass>
  );
}

function GpsChip({ gps }: { gps: GpsState }) {
  switch (gps.kind) {
    case 'fix':
      return (
        <Chip
          symbol="location.fill"
          dot={(gps.point.accuracyM ?? 99) <= 10 ? color.ok : color.accent}
          text={`GPS ±${Math.round(gps.point.accuracyM ?? 0)} m`}
        />
      );
    case 'searching':
      return <Chip symbol="location" dot={color.accent} text="GPS searching" />;
    case 'denied':
      return <Chip symbol="location.slash" dot={color.danger} text="No location access" />;
    default:
      return <Chip symbol="location" dot={color.textFaint} text="GPS starts with recording" />;
  }
}

function Readout({ label, value }: { label: string; value: string }) {
  return (
    <View style={styles.readout}>
      <Text style={styles.readoutLabel}>{label}</Text>
      <Text style={styles.readoutValue}>{value}</Text>
    </View>
  );
}

const CORNER = 22;

const styles = StyleSheet.create({
  fill: { flex: 1, backgroundColor: '#000' },
  stage: { position: 'absolute' },

  gate: { backgroundColor: color.bg, paddingHorizontal: space.xl, gap: space.xl },
  gateIcon: {
    width: 120,
    height: 120,
    borderRadius: 32,
    backgroundColor: color.surface,
    alignItems: 'center',
    justifyContent: 'center',
  },
  gateBody: { gap: space.md, alignItems: 'flex-start' },
  gateTitle: { ...type.title, fontSize: 28, lineHeight: 34, color: color.text },
  gateText: { ...type.body, color: color.textMuted },

  roi: { position: 'absolute', left: '22%', right: '22%', top: '42%', bottom: '18%' },
  roiDim: { opacity: 0.35 },
  corner: { position: 'absolute', width: CORNER, height: CORNER, borderColor: 'rgba(242,182,50,0.85)' },
  tl: { top: 0, left: 0, borderTopWidth: 2, borderLeftWidth: 2, borderTopLeftRadius: 6 },
  tr: { top: 0, right: 0, borderTopWidth: 2, borderRightWidth: 2, borderTopRightRadius: 6 },
  bl: { bottom: 0, left: 0, borderBottomWidth: 2, borderLeftWidth: 2, borderBottomLeftRadius: 6 },
  br: { bottom: 0, right: 0, borderBottomWidth: 2, borderRightWidth: 2, borderBottomRightRadius: 6 },

  topRow: { position: 'absolute', flexDirection: 'row', alignItems: 'flex-start', gap: space.sm },
  status: { flexDirection: 'row', flexWrap: 'wrap', gap: space.sm, flexShrink: 1 },
  pill: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    borderRadius: 999,
    paddingHorizontal: 12,
    paddingVertical: 7,
  },
  pillDot: { width: 7, height: 7, borderRadius: 4 },
  pillText: { ...type.footnote, color: color.text },
  pillMono: { fontFamily: font.mono, fontSize: 14, color: color.text, fontVariant: ['tabular-nums'] },
  recDot: { width: 9, height: 9, borderRadius: 5, backgroundColor: color.danger },

  rail: { position: 'absolute', top: 0, bottom: 0, justifyContent: 'center', alignItems: 'center', gap: 6 },
  recordOuter: { width: 78, height: 78, borderRadius: 39, alignItems: 'center', justifyContent: 'center' },
  recordInner: { width: 58, height: 58, borderRadius: 29, backgroundColor: color.danger },
  stopInner: { width: 30, height: 30, borderRadius: 7, backgroundColor: color.danger },
  railLabel: { ...type.label, color: color.text, textShadowColor: 'rgba(0,0,0,0.6)', textShadowRadius: 4 },

  // Glass views are positioned through a plain wrapper: absolute offsets set
  // directly on the native glass view looked unreliable on the device (the v0.2
  // hint showed mid-screen), so a plain View carries the offsets.
  anchor: { position: 'absolute', alignItems: 'flex-start' },
  readouts: { borderRadius: 22, paddingHorizontal: space.lg, paddingVertical: space.md, gap: 6 },
  readoutRow: { flexDirection: 'row', gap: space.xl },
  readout: { gap: 2 },
  readoutLabel: { ...type.label, fontSize: 10, color: color.textMuted },
  readoutValue: { fontFamily: font.mono, fontSize: 18, color: color.text, fontVariant: ['tabular-nums'] },
  coords: { fontFamily: font.mono, fontSize: 11, color: color.textMuted },

  hint: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: space.sm,
    borderRadius: 999,
    paddingHorizontal: 14,
    paddingVertical: 8,
  },
  hintText: { ...type.footnote, color: color.textMuted },
  tapHint: {
    position: 'absolute',
    ...type.caption,
    color: 'rgba(236,233,226,0.75)',
    textShadowColor: 'rgba(0,0,0,0.6)',
    textShadowRadius: 4,
  },

  primary: { backgroundColor: color.accent, borderRadius: 999, paddingVertical: 13, paddingHorizontal: space.xl },
  pressed: { opacity: 0.8 },
  primaryText: { ...type.headline, color: color.accentInk },
});
