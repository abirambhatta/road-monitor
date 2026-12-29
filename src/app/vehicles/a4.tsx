import * as Haptics from 'expo-haptics';
import { router, useLocalSearchParams } from 'expo-router';
import { useMemo, useState } from 'react';
import { Alert, Image, Pressable, ScrollView, StyleSheet, Text, useWindowDimensions, View } from 'react-native';

import type { Snapshot } from '../../../modules/road-detector';
import { Group, Row, ui, useContentStyle } from '../../components/ui';
import { A4_LONG_CM, A4_SHORT_CM, fitA4, measureA4, type Point, rankSheets } from '../../domain/a4';
import { activeVehicle, setHeight, updateVehicle, useSetup } from '../../state/setup';
import { color, radius, space, type } from '../../theme';

const pct = (v: number) => `${v >= 0 ? '+' : ''}${v.toFixed(1)}%`;

/**
 * A4 sheet check, step 2: the sheet's 4 corners on the photo (found by the app, or tapped), then the sheet measured
 * with the calibration and the tilt correction and camera height that give it its true size.
 */
export default function A4Check() {
  const { snap: raw } = useLocalSearchParams<{ snap?: string }>();
  const snap = useMemo<Snapshot | null>(() => {
    try {
      return raw ? (JSON.parse(raw) as Snapshot) : null;
    } catch {
      return null;
    }
  }, [raw]);
  const content = useContentStyle();
  const { width: screenW } = useWindowDimensions();
  const setup = useSetup();
  const vehicle = activeVehicle(setup);
  const tape = vehicle?.heightCm ?? null;
  // Sheets found in the photo, best A4 match first. Corners as fractions of the photo shown (0-1).
  // Plain computation: the React Compiler memoises it.
  const found = (() => {
    if (!snap?.sheets?.length) return [];
    const toFrac = (p: Point): Point => (snap.flipped ? { x: 1 - p.x / snap.width, y: 1 - p.y / snap.height } : { x: p.x / snap.width, y: p.y / snap.height });
    const frame = snap.sheets.map((c) => c.corners.map((p) => toFrameOf(snap, p)));
    return rankSheets(frame, { ...snapInput(snap), heightCm: tape }).map((r) => ({
      corners: r.corners.map(toFrac),
      source: snap.sheets![r.index].source,
    }));
  })();
  const [pick, setPick] = useState(0);
  const [corners, setCorners] = useState<Point[]>(() => found[0]?.corners ?? []);
  /** The found corners were changed by hand. */
  const [moved, setMoved] = useState(false);
  const [zoomed, setZoomed] = useState(false);

  if (!snap) {
    return (
      <View style={[ui.screen, styles.center]}>
        <Text style={ui.body}>No photo. Start the A4 check from Vehicles.</Text>
      </View>
    );
  }

  const shownW = screenW - space.lg * 2;
  const shownH = (shownW * snap.height) / snap.width;
  // Photo fraction → camera frame pixel (the photo is turned upright when the phone was upside down).
  const toFrame = (p: Point) => toFrameOf(snap, p);
  const auto = found.length > 0 && corners.length === 4 && !moved && pick < found.length;

  const onTap = (x: number, y: number) => {
    const p = { x: Math.min(1, Math.max(0, x / shownW)), y: Math.min(1, Math.max(0, y / shownH)) };
    Haptics.selectionAsync();
    setMoved(true);
    setCorners((c) => {
      if (c.length < 4) return [...c, p];
      // All 4 placed: a tap moves the nearest corner (fine adjustment, zoomed in).
      let k = 0;
      c.forEach((q, i) => {
        if (Math.hypot(q.x - p.x, q.y - p.y) < Math.hypot(c[k].x - p.x, c[k].y - p.y)) k = i;
      });
      return c.map((q, i) => (i === k ? p : q));
    });
  };

  // Without a tape height, any height works for the fit (sizes scale with it); 100 cm is only a placeholder.
  const base = snapInput(snap);
  const frameCorners = corners.map(toFrame);
  const four = corners.length === 4;
  const result = four && tape != null ? measureA4(frameCorners, { ...base, heightCm: tape }) : null;
  const onRoad = four ? measureA4(frameCorners, { ...base, heightCm: tape ?? 100 }) : null;
  const fit = four ? fitA4(frameCorners, { ...base, heightCm: tape ?? 100 }) : null;
  const cornerSource = !found.length || pick >= found.length ? 'tapped' : moved ? 'found, then moved' : 'found';

  const problems: string[] = [];
  if (snap.holding === 'portrait') problems.push('The phone was upright. Mount it sideways (landscape) as when riding.');
  if (snap.spreadDeg > 2) problems.push(`The phone moved while the photo was taken (${snap.spreadDeg}°). Retake it with the vehicle still.`);
  if (four && !onRoad) problems.push('A corner is above the horizon. Check the corners.');

  const save = (useFit: boolean) => {
    if (!vehicle || (!result && !(useFit && fit))) return;
    const check = {
      a4: {
        at: snap.takenAt,
        photo: snap.path,
        heightUsedCm: result ? tape : null,
        longCm: result?.longCm ?? null,
        shortCm: result?.shortCm ?? null,
        longErrPct: result?.longErrPct ?? null,
        shortErrPct: result?.shortErrPct ?? null,
        distanceM: (result ?? fit?.check)?.distanceM ?? null,
        tapSpreadPct: (result ?? fit?.check)?.tapSpreadPct ?? null,
        focalSource: (result ?? fit?.check)?.focalSource ?? '',
        stabilization: snap.stabilization,
        corners: cornerSource,
        fitTiltOffsetDeg: fit ? fit.tiltOffsetDeg : null,
        fitHeightCm: fit ? fit.heightCm : null,
      },
    };
    if (useFit && fit) setHeight(vehicle.id, fit.heightCm, 'A4 check', check);
    else updateVehicle(vehicle.id, check);
    Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
    router.back();
  };

  return (
    <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
      <Text style={[ui.body, styles.help]}>
        {auto
          ? 'Found the sheet (yellow outline). Check each corner sits on the paper’s corner: zoom in and tap near a corner to move it.'
          : corners.length < 4
            ? `${found.length ? '' : 'The sheet was not found automatically. '}Tap corner ${corners.length + 1} of 4 of the sheet. Pinch to zoom for accuracy.`
            : 'All 4 corners set. Zoom in and tap near a corner to move it exactly onto the paper’s corner.'}
      </Text>

      <ScrollView
        style={[styles.photoBox, { width: shownW, height: shownH }]}
        maximumZoomScale={8}
        minimumZoomScale={1}
        bouncesZoom
        centerContent
        onScroll={(e) => setZoomed((e.nativeEvent.zoomScale ?? 1) > 1.05)}
        scrollEventThrottle={64}
      >
        <Pressable onPress={(e) => onTap(e.nativeEvent.locationX, e.nativeEvent.locationY)}>
          <Image source={{ uri: `file://${snap.path}` }} style={{ width: shownW, height: shownH }} />
          {four
            ? orderedEdges(corners, shownW, shownH).map((e, i) => (
                <View
                  key={`e${i}`}
                  pointerEvents="none"
                  style={[
                    styles.edge,
                    { left: e.cx - e.len / 2, top: e.cy - 0.75, width: e.len, transform: [{ rotate: `${e.angle}rad` }] },
                  ]}
                />
              ))
            : null}
          {corners.map((p, i) => (
            <View
              key={i}
              pointerEvents="none"
              style={[styles.dot, { left: p.x * shownW - DOT / 2, top: p.y * shownH - DOT / 2 }]}
            >
              <Text style={styles.dotText}>{i + 1}</Text>
            </View>
          ))}
        </Pressable>
      </ScrollView>
      <View style={styles.tools}>
        <Pressable
          style={styles.tool}
          onPress={() => {
            setMoved(true);
            setCorners((c) => c.slice(0, -1));
          }}
          disabled={!corners.length}
        >
          <Text style={[styles.toolText, !corners.length && { color: color.textFaint }]}>Undo</Text>
        </Pressable>
        <Pressable
          style={styles.tool}
          onPress={() => {
            setPick(found.length);
            setMoved(false);
            setCorners([]);
          }}
          disabled={!corners.length}
        >
          <Text style={[styles.toolText, !corners.length && { color: color.textFaint }]}>Tap myself</Text>
        </Pressable>
        {found.length > 1 ? (
          <Pressable
            style={styles.tool}
            onPress={() => {
              const n = (Math.min(pick, found.length - 1) + 1) % found.length;
              setPick(n);
              setMoved(false);
              setCorners(found[n].corners);
            }}
          >
            <Text style={styles.toolText}>Other shape ({found.length})</Text>
          </Pressable>
        ) : null}
        <Text style={styles.zoomNote}>{zoomed ? 'Zoomed' : ''}</Text>
      </View>

      {problems.length ? (
        <Group title="Check">
          {problems.map((t) => (
            <Row key={t} icon="exclamationmark.triangle" iconTint={color.danger} label={t} />
          ))}
        </Group>
      ) : null}

      {result ? (
          <Group
            title="Measured with the current calibration"
            footer={`Camera height ${tape} cm (${vehicle?.heightFrom ?? 'saved'}), tilt from the motion sensors at the photo, focal length from the ${result.focalSource}. Corner placement alone moves the size by about ±${result.tapSpreadPct.toFixed(1)}%.`}
          >
            <Row label="Long side" detail={`True ${A4_LONG_CM} cm`} value={`${result.longCm.toFixed(1)} cm · ${pct(result.longErrPct)}`} />
            <Row label="Short side" detail={`True ${A4_SHORT_CM} cm`} value={`${result.shortCm.toFixed(1)} cm · ${pct(result.shortErrPct)}`} />
            <Row label="Distance to the sheet" value={`${result.distanceM.toFixed(2)} m`} />
          </Group>
      ) : null}

      {four && onRoad ? (
        <>
          <Group
            title="Fitted from the sheet"
            footer={
              fit
                ? `The tilt change and camera height that give the sheet its true shape and size (no tape needed). Sheet ${fit.check.distanceM.toFixed(2)} m away. One photo is rough (in tests with simulated photos: about ±0.8° and ±4 cm at 2 m); repeat the check and compare before using it.`
                : 'No fit: turn the sheet so its long side points along the road (straight ahead), not at an angle.'
            }
          >
            <Row
              label="Tilt correction"
              value={fit ? `${fit.tiltOffsetDeg >= 0 ? '+' : ''}${fit.tiltOffsetDeg.toFixed(1)}°` : '—'}
            />
            <Row label="Camera height" value={fit ? `${fit.heightCm.toFixed(1)} cm` : '—'} />
          </Group>
          {result ? (
            <Pressable style={styles.button} onPress={() => save(false)}>
              <Text style={styles.buttonText}>Save result</Text>
            </Pressable>
          ) : null}
          {fit ? (
            <Pressable
              style={[styles.button, result ? styles.buttonQuiet : null]}
              onPress={() =>
                Alert.alert(
                  'Use the fitted height?',
                  tape != null
                    ? `Replaces the saved ${tape} cm with ${fit.heightCm.toFixed(1)} cm. The result is saved too.`
                    : `Sets the camera height to ${fit.heightCm.toFixed(1)} cm. Then repeat the check with the sheet at another distance: it should measure close to 29.7 × 21.0 cm.`,
                  [
                    { text: 'Cancel', style: 'cancel' },
                    { text: 'Use it', onPress: () => save(true) },
                  ],
                )
              }
            >
              <Text style={[styles.buttonText, result ? { color: color.accent } : null]}>
                {result ? 'Save and use the fitted height' : 'Use the fitted height'}
              </Text>
            </Pressable>
          ) : null}
        </>
      ) : null}
    </ScrollView>
  );
}

const DOT = 18;

/** Camera frame pixel for a point given as a fraction of the photo (the photo is upright if the phone was upside down). */
function toFrameOf(snap: Snapshot, p: Point): Point {
  return snap.flipped ? { x: (1 - p.x) * snap.width, y: (1 - p.y) * snap.height } : { x: p.x * snap.width, y: p.y * snap.height };
}

function snapInput(snap: Snapshot) {
  return { width: snap.width, height: snap.height, gravity: snap.gravity, fovDeg: snap.fovDeg, intrinsics: snap.intrinsics };
}

/** The sheet's outline on screen: 4 edges around the corners' centre, whatever order the corners are in. */
function orderedEdges(c: Point[], w: number, h: number) {
  const pts = c.map((p) => ({ x: p.x * w, y: p.y * h }));
  const mx = pts.reduce((s, p) => s + p.x, 0) / pts.length;
  const my = pts.reduce((s, p) => s + p.y, 0) / pts.length;
  pts.sort((a, b) => Math.atan2(a.y - my, a.x - mx) - Math.atan2(b.y - my, b.x - mx));
  return pts.map((a, i) => {
    const b = pts[(i + 1) % pts.length];
    return { cx: (a.x + b.x) / 2, cy: (a.y + b.y) / 2, len: Math.hypot(b.x - a.x, b.y - a.y), angle: Math.atan2(b.y - a.y, b.x - a.x) };
  });
}

const styles = StyleSheet.create({
  center: { alignItems: 'center', justifyContent: 'center', padding: space.xl },
  help: { color: color.textMuted },
  photoBox: { alignSelf: 'center', borderRadius: radius.md, backgroundColor: '#000' },
  dot: {
    position: 'absolute',
    width: DOT,
    height: DOT,
    borderRadius: DOT / 2,
    borderWidth: 1.5,
    borderColor: '#FFD60A',
    backgroundColor: 'rgba(0,0,0,0.35)',
    alignItems: 'center',
    justifyContent: 'center',
  },
  edge: { position: 'absolute', height: 1.5, backgroundColor: '#FFD60A' },
  dotText: { fontSize: 10, fontWeight: '700', color: '#FFD60A' },
  tools: { flexDirection: 'row', gap: space.lg, alignItems: 'center' },
  tool: { paddingVertical: space.sm },
  toolText: { ...type.body, color: color.accent },
  zoomNote: { ...type.footnote, color: color.textFaint, marginLeft: 'auto' },
  button: {
    backgroundColor: color.accent,
    borderRadius: radius.md,
    paddingVertical: space.md,
    alignItems: 'center',
  },
  buttonQuiet: { backgroundColor: 'transparent', borderWidth: 1, borderColor: color.accent },
  buttonText: { ...type.headline, color: color.accentInk },
});
