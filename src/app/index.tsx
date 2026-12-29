import { CameraView, useCameraPermissions, type LensInfo } from 'expo-camera';
import * as Haptics from 'expo-haptics';
import { activateKeepAwakeAsync, deactivateKeepAwake } from 'expo-keep-awake';
import * as Location from 'expo-location';
import { router, useFocusEffect, useLocalSearchParams } from 'expo-router';
import { Accelerometer } from 'expo-sensors';
import { SymbolView } from 'expo-symbols';
import type { SFSymbol } from 'sf-symbols-typescript';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Animated, Linking, Pressable, StyleSheet, Text, useWindowDimensions, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import {
  getAvailableLenses,
  isLidarApp,
  isLidarSupported,
  isLidarWideApp,
  isRoadDetectorAvailable,
  LidarScanView,
  RoadDetectorView,
  type DetectorStatus,
  type LidarScanHandle,
  type RecordingFinished,
  type RoadDetectorHandle,
} from '../../modules/road-detector';
import { Glass, GlassButton, GlassGroup } from '../components/glass';
import { HeightCard } from '../components/heightCard';
import { VEHICLE_SYMBOL } from '../components/ui';
import { activeVehicle, isCalibrated, rideInfo, sizingInfo, updateVehicle, useSetup } from '../state/setup';
import { distanceM, formatCoord, formatDuration } from '../domain/format';
import type { GeoPoint } from '../domain/types';
import { setRecording } from '../state/recording';
import { color, font, space, type } from '../theme';

type GpsState =
  | { kind: 'off' }
  | { kind: 'denied' }
  | { kind: 'searching' }
  | { kind: 'fix'; point: GeoPoint; speedKmh: number | null };

const KEEP_AWAKE_TAG = 'inspection';
/** Keeps the screen on while the boxed video is made: iOS stops video encoding when the screen locks. */
const KEEP_AWAKE_SAVING = 'boxed-video';
/** Room left for the portrait tab bar (it floats over the bottom edge). */
const TAB_BAR_ALLOWANCE = 64;
/** Width of the record button column on the right of the stage. */
const RAIL_WIDTH = 78;

/** Back lenses offered as zoom steps, like the Camera app. No free pinch zoom:
 *  a fixed lens per ride keeps the footage (and later measurements) consistent. */
const LENSES: { deviceType: string; label: string }[] = [
  { deviceType: 'AVCaptureDeviceTypeBuiltInUltraWideCamera', label: '0.5×' },
  { deviceType: 'AVCaptureDeviceTypeBuiltInWideAngleCamera', label: '1×' },
  { deviceType: 'AVCaptureDeviceTypeBuiltInTelephotoCamera', label: 'Tele' },
];
/** RM LiDAR app: one fixed camera (picture + depth), so no lens, 60 fps or stabilisation buttons. */
const LIDAR_APP = isLidarApp();
/** RM LiDAR Wide app: 0.5x picture, LiDAR depth inside the dashed frame. */
const LIDAR_WIDE_APP = isLidarWideApp();
/** The LiDAR can measure the camera height while parked. The RM LiDAR apps read it by themselves. */
const LIDAR_HEIGHT = !LIDAR_APP && LidarScanView != null && isLidarSupported();
const DEFAULT_LENS = 'AVCaptureDeviceTypeBuiltInWideAngleCamera';
/** Button text for the stabilisation the camera really uses (it can fall back to a weaker mode by itself). */
const STEADY_LABEL: Record<string, string> = {
  cinematicExtendedEnhanced: 'STB max',
  cinematicExtended: 'STB+',
  cinematic: 'STB+',
  standard: 'STB',
  off: 'STB off',
};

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
  const camera = useRef<CameraView>(null);
  const [lenses, setLenses] = useState<string[]>(() => {
    // The native detector reports this phone's lenses straight away; CameraView only once ready.
    const found = isRoadDetectorAvailable ? getAvailableLenses() : [];
    const types = LENSES.map((l) => l.deviceType).filter((t) => found.includes(t));
    return types.length ? types : [DEFAULT_LENS];
  });
  const [lens, setLens] = useState(DEFAULT_LENS);
  // Focus lock: road distance barely changes while riding, so a locked focus
  // avoids the autofocus "hunting" that blurs frames. Locks itself on Start.
  const [focusLocked, setFocusLocked] = useState(false);
  const focusBeforeStart = useRef(false);
  // Strong stabilisation (the strongest mode the camera offers) for a shaking mount; standard is the light one.
  // Standard by default: strong (cinematic) stabilisation delays the frames the model and the screen get by
  // seconds (measured 2-3 s on the phone, v0.11).
  const [strongSteady, setStrongSteady] = useState(false);
  // Camera frame rate: 60 fps halves motion blur at riding speed; 30 fps keeps recordings small.
  const [frameRate, setFrameRate] = useState<30 | 60>(30);
  // On-device detector (native module). Null fields until the first status arrives.
  const detector = useRef<RoadDetectorHandle>(null);
  const [status, setStatus] = useState<DetectorStatus | null>(null);
  /** After Stop: the boxed copy of the ride is being made (0–1), then a short result line. */
  const [saving, setSaving] = useState<number | null>(null);
  /** The boxed video was interrupted (app left the screen) and restarts when the app is back. */
  const [savingWaiting, setSavingWaiting] = useState(false);
  const [savedNote, setSavedNote] = useState<string | null>(null);
  // A4 sheet check, opened from Vehicles (/?a4=1): take one photo with the ride camera.
  const params = useLocalSearchParams<{ a4?: string; height?: string }>();
  const a4Mode = params.a4 === '1' && RoadDetectorView != null;
  const [a4Busy, setA4Busy] = useState(false);
  const [a4Error, setA4Error] = useState<string | null>(null);

  useEffect(() => {
    if (saving != null) activateKeepAwakeAsync(KEEP_AWAKE_SAVING);
    else deactivateKeepAwake(KEEP_AWAKE_SAVING);
  }, [saving]);
  useEffect(
    () => () => {
      void deactivateKeepAwake(KEEP_AWAKE_SAVING);
    },
    [],
  );

  const takeA4Photo = () => {
    if (a4Busy) return;
    setA4Busy(true);
    setA4Error(null);
    detector.current
      ?.takeSnapshot()
      .then((snap) => {
        Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
        router.setParams({ a4: undefined });
        router.push({ pathname: '/vehicles/a4', params: { snap: JSON.stringify(snap) } });
      })
      .catch((e: Error) => setA4Error(e.message))
      .finally(() => setA4Busy(false));
  };

  const side = useLandscapeSide(focused);
  const setup = useSetup();
  const vehicle = activeVehicle(setup);
  const vehicleInfo = useMemo(() => rideInfo(vehicle), [vehicle]);
  const sizing = useMemo(() => sizingInfo(vehicle), [vehicle]);
  // Sizes follow the angle by themselves. Only a big change that stays (`moved`, 10° for 10 s) means the mount itself
  // moved: then the height is measured again once the ride is stopped, because the LiDAR and the recording cannot use
  // the camera at the same time.
  const mount = status?.mount;
  const moved = inspecting && mount?.moved === true;
  const heightDue = vehicle?.heightDue != null;
  const vehicleId = vehicle?.id;
  useEffect(() => {
    if (!moved || heightDue || !vehicleId) return;
    updateVehicle(vehicleId, {
      heightDue: { at: new Date().toISOString(), tiltDeg: mount?.tiltDiffDeg ?? 0, leanDeg: mount?.leanDiffDeg ?? 0 },
    });
  }, [moved, heightDue, vehicleId, mount?.tiltDiffDeg, mount?.leanDiffDeg]);
  const lidar = useRef<LidarScanHandle>(null);
  const [autoHeight, setAutoHeight] = useState(false);
  const heightMode = LIDAR_HEIGHT && !inspecting && vehicle != null && (autoHeight || params.height === '1');
  // The normal camera needs a moment to let go before the LiDAR can start.
  const [lidarOn, setLidarOn] = useState(false);
  useEffect(() => {
    if (!heightMode) return;
    const t = setTimeout(() => setLidarOn(true), 700);
    return () => {
      clearTimeout(t);
      setLidarOn(false);
    };
  }, [heightMode]);
  const closeHeight = () => {
    setAutoHeight(false);
    router.setParams({ height: undefined });
  };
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
      setRecording(false);
      deactivateKeepAwake(KEEP_AWAKE_TAG);
    },
    [],
  );

  /** While recording, a tap on the camera hides the controls; the next tap
   *  brings them back. Nothing hides on a timer. */
  const onScreenTap = () => {
    if (inspecting) setHudVisible((v) => !v);
  };

  const loadLenses = useCallback(async () => {
    try {
      const found: LensInfo[] = (await camera.current?.getAvailableLensesAsync()) ?? [];
      const types = LENSES.map((l) => l.deviceType).filter((t) => found.some((f) => f.deviceType === t));
      if (types.length) setLenses(types);
    } catch {
      // Lens list unavailable: keep the default lens only.
    }
  }, []);

  const start = async () => {
    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Medium);
    setElapsed(0);
    setDistance(0);
    lastPoint.current = null;
    focusBeforeStart.current = focusLocked;
    setFocusLocked(true);
    setInspecting(true);
    setHudVisible(true);
    setSavedNote(null);
    // Record the ride (clean video + the model's boxes) when the detector is in this build.
    detector.current?.startRecording().catch((e: Error) => setSavedNote(`Recording failed: ${e.message}`));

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
        // Shown on screen only; the native detector saves its own GPS log with the ride.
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
    setFocusLocked(focusBeforeStart.current);
    setInspecting(false);
    setHudVisible(true);
    setGps({ kind: 'off' });
    if (detector.current) {
      detector.current
        .stopRecording()
        .then((r) => {
          if (r.stopped) setSaving(0);
          if (heightDue && LIDAR_HEIGHT) setAutoHeight(true);
        })
        .catch((e: Error) => setSavedNote(`Recording failed: ${e.message}`));
    }
  };

  const onRecordingFinished = (r: RecordingFinished) => {
    setSaving(null);
    setSavingWaiting(false);
    if (r.error) setSavedNote(`Boxed video not made (${r.error}). The recording is safe: make it in History.`);
    else if (r.savedToPhotos) setSavedNote(`Saved to Photos · ${r.potholes ?? 0} pothole(s) counted`);
    else setSavedNote(`Saved in Files › Road Monitor${r.photosError ? ` (${r.photosError})` : ''}`);
  };

  const modelChip: { text: string; dot: string } = !isRoadDetectorAvailable
    ? { text: 'Model not in this build', dot: color.textFaint }
    : !status
      ? { text: 'Model starting…', dot: color.textFaint }
      : !status.modelLoaded
        ? { text: status.modelError ?? 'No model', dot: color.danger }
        : {
            // Short, so the top row stays one line while riding.
            text: `${status.fps.toFixed(0)}/s${inspecting ? '' : ` · ${status.inferenceMs.toFixed(0)} ms`}${status.lagMs && status.lagMs > 500 ? ` · ${(status.lagMs / 1000).toFixed(1)} s late` : ''}${status.display === 'live-preview' ? ' · live view' : ''}${status.thermal === 'serious' || status.thermal === 'critical' ? ' · hot' : ''}`,
            dot: status.thermal === 'serious' || status.thermal === 'critical' ? color.accent : color.ok,
          };

  const l = status?.lidar;
  const lidarChip: { text: string; dot: string } | null = !LIDAR_APP
    ? null
    : !l
      ? { text: 'LiDAR starting…', dot: color.textFaint }
      : l.error || !l.on
        ? { text: `LiDAR off: ${l.error ?? 'not started'}`, dot: color.danger }
        : {
            text: `${LIDAR_WIDE_APP ? (l.wide ? '0.5× + ' : '1× + ') : ''}LiDAR ${l.fps.toFixed(0)}/s · ${l.centreM > 0 ? `centre ${l.centreM.toFixed(1)} m` : 'no reading in the middle'}`,
            dot: l.fps >= 5 && l.valid >= 0.2 ? color.ok : color.accent,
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
  // Keep the road frame clear of the record button column on the right and of
  // the readouts / hint at the bottom.
  const stageW = window.height;
  const roiLeftLimit = left + space.lg;
  const roiRightLimit = right + RAIL_WIDTH + space.xl;
  const roiWidth = Math.min(stageW * 0.56, stageW - roiLeftLimit - roiRightLimit);
  const roi = {
    left: roiLeftLimit + (stageW - roiLeftLimit - roiRightLimit - roiWidth) / 2,
    width: roiWidth,
    top: '42%' as const,
    bottom: bottom + (inspecting ? 92 : 52),
  };
  const lensLabel = LIDAR_WIDE_APP && l?.wide ? '0.5× + LiDAR' : LIDAR_APP ? 'LiDAR' : LENSES.find((l) => l.deviceType === lens)?.label ?? '1×';
  const stage = {
    width: window.height,
    height: window.width,
    left: (window.width - window.height) / 2,
    top: (window.height - window.width) / 2,
    transform: [{ rotate: `${side}deg` }],
  };

  return (
    <View style={styles.fill}>
      {focused && RoadDetectorView ? (
        <RoadDetectorView
          ref={detector}
          style={StyleSheet.absoluteFill}
          active={focused && !heightMode}
          lens={lens}
          focusLocked={focusLocked}
          stabilization={strongSteady ? 'strong' : 'standard'}
          frameRate={frameRate}
          rideInfo={vehicleInfo}
          sizing={sizing}
          upsideDown={side === -90}
          confidence={0.25}
          onStatus={(e) => setStatus(e.nativeEvent)}
          onExportProgress={(e) => {
            setSaving(e.nativeEvent.progress);
            setSavingWaiting(e.nativeEvent.waiting === true);
          }}
          onRecordingFinished={(e) => onRecordingFinished(e.nativeEvent)}
        />
      ) : focused ? (
        <CameraView
          ref={camera}
          style={StyleSheet.absoluteFill}
          facing="back"
          selectedLens={lens}
          autofocus={focusLocked ? 'off' : 'on'}
          videoStabilizationMode="standard"
          onCameraReady={loadLenses}
        />
      ) : null}

      {focused && heightMode && lidarOn && LidarScanView ? (
        <LidarScanView ref={lidar} style={StyleSheet.absoluteFill} active heightOnly />
      ) : null}

      {/* Tap anywhere on the camera to show / hide the recording controls */}
      <Pressable style={StyleSheet.absoluteFill} onPress={onScreenTap} accessible={false} />

      <View pointerEvents="box-none" style={[styles.stage, stage]}>
        {heightMode ? null : <RoadGuide frame={roi} dim={inspecting && !hudVisible} />}

        {/* Top row: REC + timer stay visible while recording; status chips hide with the controls */}
        <View pointerEvents="none" style={[styles.topRow, { top, left, right: right + RAIL_WIDTH + space.xl }]}>
          {inspecting ? (
            <Glass style={styles.pill} tint="rgba(229,101,75,0.18)">
              <RecDot />
              <Text style={styles.pillMono}>{formatDuration(elapsed)}</Text>
              <Text style={styles.pillText}>· {lensLabel}</Text>
              {moved && !showControls ? (
                <SymbolView name="exclamationmark.triangle.fill" size={13} tintColor={color.accent} weight="medium" />
              ) : null}
            </Glass>
          ) : null}
          {showControls && !heightMode ? (
            <GlassGroup style={[styles.status, LIDAR_APP && styles.statusWrap]} spacing={6}>
              <GpsChip gps={gps} />
              <Chip symbol="cpu" text={modelChip.text} dot={modelChip.dot} />
              {lidarChip ? <Chip symbol="ruler" text={lidarChip.text} dot={lidarChip.dot} /> : null}
              {LIDAR_WIDE_APP && l?.wideError ? (
                <Chip symbol="exclamationmark.triangle" text={`0.5× off, using 1×: ${l.wideError}`} dot={color.danger} />
              ) : null}
              {moved ? (
                <Chip symbol="exclamationmark.triangle.fill" dot={color.accent} text={movedText(mount)} />
              ) : inspecting && isCalibrated(vehicle) ? null : (
                <Chip
                  symbol={vehicle ? VEHICLE_SYMBOL[vehicle.vehicle] : 'questionmark'}
                  dot={isCalibrated(vehicle) && !heightDue ? undefined : color.accent}
                  text={
                    !vehicle
                      ? 'No vehicle set'
                      : !isCalibrated(vehicle)
                        ? LIDAR_APP
                          ? 'Not calibrated'
                          : 'Not calibrated, no sizes'
                        : heightDue
                          ? 'Measure height again'
                          : vehicle.name
                  }
                />
              )}
            </GlassGroup>
          ) : null}

        </View>

        {heightMode && vehicle ? (
          <View style={[styles.anchor, { left, top }]}>
            {/* A new card for every opening, so an automatic one always starts from the beginning. */}
            <HeightCard key={autoHeight ? 'auto' : 'manual'} lidar={lidar} vehicle={vehicle} auto={autoHeight} onClose={closeHeight} />
          </View>
        ) : null}

        {showControls && !heightMode ? (
          <>
            {/* Right column, like the iOS Camera app in landscape: lens steps,
                record / stop, focus lock */}
            <View style={[styles.rail, { right }]} pointerEvents="box-none">
              {!inspecting && !LIDAR_APP && lenses.length > 1 ? (
                <GlassGroup style={styles.lensGroup} spacing={4}>
                  {LENSES.filter((l) => lenses.includes(l.deviceType)).map((l) => (
                    <GlassButton
                      key={l.deviceType}
                      onPress={() => {
                        Haptics.selectionAsync();
                        setLens(l.deviceType);
                      }}
                      style={styles.lensButton}
                      tint={lens === l.deviceType ? 'rgba(242,182,50,0.28)' : undefined}
                      accessibilityLabel={`Lens ${l.label}`}
                    >
                      <Text style={[styles.lensText, lens === l.deviceType && styles.lensTextActive]}>{l.label}</Text>
                    </GlassButton>
                  ))}
                </GlassGroup>
              ) : null}
              <GlassButton
                onPress={inspecting ? stop : start}
                style={styles.recordOuter}
                accessibilityLabel={inspecting ? 'Stop inspection' : 'Start inspection'}
              >
                <View style={inspecting ? styles.stopInner : styles.recordInner} />
              </GlassButton>
              <Text style={styles.railLabel}>{inspecting ? 'Stop' : 'Start'}</Text>
            </View>

            {/* Small camera settings in one row at the bottom right, next to the record column */}
            <GlassGroup style={[styles.tools, { right: right + RAIL_WIDTH + space.md, bottom }]} spacing={6}>
              <GlassButton
                onPress={() => {
                  Haptics.selectionAsync();
                  setFocusLocked((v) => !v);
                }}
                style={styles.afButton}
                tint={focusLocked ? 'rgba(242,182,50,0.28)' : undefined}
                accessibilityLabel={focusLocked ? 'Unlock focus' : 'Lock focus'}
              >
                <SymbolView
                  name={focusLocked ? 'lock.fill' : 'lock.open'}
                  size={12}
                  tintColor={focusLocked ? color.accent : color.text}
                />
                <Text style={[styles.lensText, focusLocked && styles.lensTextActive]}>AF</Text>
              </GlassButton>
              {RoadDetectorView && !LIDAR_APP ? (
                <GlassButton
                  onPress={() => {
                    Haptics.selectionAsync();
                    setStrongSteady((v) => !v);
                  }}
                  style={styles.afButton}
                  tint={strongSteady ? 'rgba(242,182,50,0.28)' : undefined}
                  accessibilityLabel={strongSteady ? 'Use standard stabilisation' : 'Use strong stabilisation'}
                >
                  <Text style={[styles.lensText, strongSteady && styles.lensTextActive]}>
                    {STEADY_LABEL[status?.stabilization ?? ''] ?? 'STB'}
                  </Text>
                </GlassButton>
              ) : null}
              {RoadDetectorView && !LIDAR_APP && !inspecting ? (
                <GlassButton
                  onPress={() => {
                    Haptics.selectionAsync();
                    setFrameRate((v) => (v === 30 ? 60 : 30));
                  }}
                  style={styles.afButton}
                  tint={frameRate === 60 ? 'rgba(242,182,50,0.28)' : undefined}
                  accessibilityLabel={frameRate === 60 ? 'Use 30 frames per second' : 'Use 60 frames per second'}
                >
                  <Text style={[styles.lensText, frameRate === 60 && styles.lensTextActive]}>
                    {status?.cameraFps ? Math.round(status.cameraFps) : frameRate}
                  </Text>
                </GlassButton>
              ) : null}
            </GlassGroup>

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
                    <Readout label="Potholes" value={String(status?.potholes ?? 0)} />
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
                  <SymbolView
                    name={saving != null ? 'arrow.down.circle' : 'iphone.landscape'}
                    size={16}
                    tintColor={color.textMuted}
                  />
                  <Text style={styles.hintText}>
                    {saving != null
                      ? savingWaiting
                        ? 'Video with boxes paused: it starts again now the app is open'
                        : `Keep the app open: saving the video with boxes… ${Math.round(saving * 100)}%`
                      : (savedNote ??
                        `Mount in landscape · road in the frame${status?.modelLoaded ? '' : ' · preview only, no model'}`)}
                  </Text>
                </Glass>
              </View>
            )}

            {a4Mode && !inspecting ? (
              <View style={[styles.anchor, { left, top }]}>
                <Glass style={styles.a4Card}>
                  <Text style={styles.a4Title}>A4 sheet check</Text>
                  <Text style={styles.hintText}>
                    Lay an A4 sheet flat on the road about 2–4 m ahead, long side pointing straight ahead, fully in
                    view and away from white paint. Phone in its mount as when riding, vehicle still. The photo is
                    taken after 1 s of keeping still; the app then finds the sheet.
                  </Text>
                  {a4Error ? <Text style={[styles.hintText, { color: color.danger }]}>{a4Error}</Text> : null}
                  <View style={styles.a4Buttons}>
                    <GlassButton onPress={takeA4Photo} style={styles.a4Button} accessibilityLabel="Take the A4 photo">
                      <Text style={[styles.lensText, styles.lensTextActive]}>{a4Busy ? 'Hold still…' : 'Take photo'}</Text>
                    </GlassButton>
                    <GlassButton
                      onPress={() => {
                        router.setParams({ a4: undefined });
                        setA4Error(null);
                      }}
                      style={styles.a4Button}
                      accessibilityLabel="Cancel the A4 check"
                    >
                      <Text style={styles.lensText}>Cancel</Text>
                    </GlassButton>
                  </View>
                </Glass>
              </View>
            ) : null}

            {inspecting ? (
              <Text pointerEvents="none" style={[styles.tapHint, { right: right + RAIL_WIDTH + space.md, bottom: bottom + 44 }]}>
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
function RoadGuide({
  frame,
  dim,
}: {
  frame: { left: number; width: number; top: `${number}%`; bottom: number };
  dim: boolean;
}) {
  return (
    <View pointerEvents="none" style={[styles.roi, frame, dim && styles.roiDim]}>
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

/** "Angle +12°": how far the tilt (or, if that is fine, the lean) is from the calibration. */
function movedText(m: DetectorStatus['mount']): string {
  const tilt = m?.tiltDiffDeg ?? 0;
  const d = Math.abs(tilt) > 10 ? tilt : (m?.leanDiffDeg ?? 0);
  return `Angle ${d >= 0 ? '+' : ''}${d.toFixed(0)}°`;
}

function Chip({ symbol, text, dot }: { symbol: SFSymbol; text: string; dot?: string }) {
  return (
    <Glass style={styles.pill}>
      {dot ? <View style={[styles.pillDot, { backgroundColor: dot }]} /> : null}
      <SymbolView name={symbol} size={13} tintColor={color.textMuted} weight="medium" />
      <Text style={styles.pillText} numberOfLines={1}>
        {text}
      </Text>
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

  roi: { position: 'absolute' },
  roiDim: { opacity: 0.35 },
  corner: { position: 'absolute', width: CORNER, height: CORNER, borderColor: 'rgba(242,182,50,0.85)' },
  tl: { top: 0, left: 0, borderTopWidth: 2, borderLeftWidth: 2, borderTopLeftRadius: 6 },
  tr: { top: 0, right: 0, borderTopWidth: 2, borderRightWidth: 2, borderTopRightRadius: 6 },
  bl: { bottom: 0, left: 0, borderBottomWidth: 2, borderLeftWidth: 2, borderBottomLeftRadius: 6 },
  br: { bottom: 0, right: 0, borderBottomWidth: 2, borderRightWidth: 2, borderBottomRightRadius: 6 },

  topRow: { position: 'absolute', flexDirection: 'row', alignItems: 'flex-start', gap: space.sm },
  status: { flexDirection: 'row', gap: space.sm, flexShrink: 1 },
  /** The RM LiDAR apps have more to show. */
  statusWrap: { flexWrap: 'wrap' },
  pill: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    borderRadius: 999,
    paddingHorizontal: 12,
    paddingVertical: 7,
    flexShrink: 1,
  },
  pillDot: { width: 7, height: 7, borderRadius: 4 },
  pillText: { ...type.footnote, color: color.text, flexShrink: 1 },
  pillMono: { fontFamily: font.mono, fontSize: 14, color: color.text, fontVariant: ['tabular-nums'] },
  recDot: { width: 9, height: 9, borderRadius: 5, backgroundColor: color.danger },

  rail: {
    position: 'absolute',
    top: 0,
    bottom: 0,
    width: RAIL_WIDTH,
    justifyContent: 'center',
    alignItems: 'center',
    gap: space.sm,
  },
  lensGroup: { gap: 6, alignItems: 'center', marginBottom: space.xs },
  lensButton: { width: 44, height: 44, borderRadius: 22, alignItems: 'center', justifyContent: 'center' },
  lensText: { ...type.footnote, fontWeight: '600', color: color.text },
  lensTextActive: { color: color.accent },
  afButton: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 4,
    height: 34,
    paddingHorizontal: 12,
    borderRadius: 17,
  },
  tools: { position: 'absolute', flexDirection: 'row', alignItems: 'center', gap: 6 },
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
  a4Card: { maxWidth: 360, padding: space.md, gap: space.sm, borderRadius: 16 },
  a4Title: { ...type.headline, color: color.text },
  a4Buttons: { flexDirection: 'row', gap: space.sm },
  a4Button: { paddingHorizontal: space.lg, height: 40, borderRadius: 20, justifyContent: 'center' },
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
