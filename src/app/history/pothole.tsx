import { router, Stack, useLocalSearchParams, useSegments } from 'expo-router';
import { useEffect, useState } from 'react';
import { Image, Linking, ScrollView, StyleSheet, Text, View } from 'react-native';

import { readRide, type RideDetail } from '../../../modules/road-detector';
import { EmptyState, Group, Row, ui, useContentStyle } from '../../components/ui';
import { formatCoord, googleMapsUrl } from '../../domain/format';
import { isUnsure, kindOf } from '../../domain/priority';
import { formatKg, formatLitres, repairFor } from '../../domain/repair';
import { ROAD_COLOR, ROAD_LABEL, ROAD_PRIORITY, ROADS_CREDIT, roadAt } from '../../domain/roads';
import { dayLabel, rideDay, rideTime, videoTime } from '../../state/rides';
import { useSetup } from '../../state/setup';
import { color, radius, space } from '../../theme';

const GPS_METHOD: Record<string, string> = {
  interpolated: 'between two fixes',
  nearest: 'nearest fix',
  none: 'no fix near this time',
};

/** One pothole record: its photo, when and where it was seen, and what is not measured yet. Also shown by map/pothole. */
export default function PotholeDetail() {
  const { folder, id } = useLocalSearchParams<{ folder: string; id: string }>();
  const fromMap = useSegments()[0] === 'map';
  const content = useContentStyle();
  const { mix } = useSetup();
  const [loaded, setLoaded] = useState<{ folder: string; ride: RideDetail | null; error?: string } | null>(null);

  useEffect(() => {
    if (!folder) return;
    let live = true;
    readRide(folder)
      .then((ride) => live && setLoaded({ folder, ride }))
      .catch((e: Error) => live && setLoaded({ folder, ride: null, error: e.message }));
    return () => {
      live = false;
    };
  }, [folder]);

  const ride = loaded?.folder === folder ? loaded.ride : null;
  const p = [...(ride?.potholes ?? []), ...(ride?.others ?? [])].find((x) => String(x.id) === id);

  if (loaded && !p) {
    return (
      <View style={ui.screen}>
        <Stack.Screen options={{ title: 'Not found' }} />
        <EmptyState symbol="questionmark.circle" title="This pothole record isn't on the phone">
          {loaded.error ? <Text style={ui.footnote}>{loaded.error}</Text> : null}
        </EmptyState>
      </View>
    );
  }
  if (!p || !ride) return <View style={ui.screen} />;

  const placed = p.lat != null && p.lon != null;
  const where = placed ? { latitude: p.lat as number, longitude: p.lon as number } : null;
  const isPothole = p.class === 'pothole';
  const repair = isPothole ? repairFor(p, mix) : null;
  const road = where ? roadAt(where.latitude, where.longitude, p.course_deg) : null;

  return (
    <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
      <Stack.Screen options={{ title: `${kindOf(p)} #${p.id}` }} />

      {p.photoPath ? (
        <Image source={{ uri: `file://${p.photoPath}` }} style={styles.photo} resizeMode="contain" />
      ) : (
        <View style={[styles.photo, styles.noPhoto]}>
          <Text style={ui.footnote}>No photo saved for this pothole</Text>
        </View>
      )}

      <Group title="Found">
        <Row label="Ride" value={`${dayLabel(rideDay(ride.name), false)}, ${rideTime(ride.name)}`} />
        <Row label="Time in the video" value={`${videoTime(p.t_first)} – ${videoTime(p.t_last)}`} mono />
        <Row label="Detector confidence" value={`${Math.round(p.conf_best * 100)}%`} detail="Best frame" />
        <Row label="Seen in" value={`${p.frames_seen} checked frames`} detail={isUnsure(p) ? 'The app is not sure about this one: check the photo' : undefined} />
        {p.bump_g != null ? (
          <Row
            label="Bump just after"
            value={`${p.bump_g.toFixed(2)} g`}
            detail="Largest up-down jolt in the 1.5 s after it left the picture. Not checked: you may have gone round it."
          />
        ) : null}
        {p.view_clear === false ? (
          <Row label="Photo" detail="The pothole touched the frame edge in every view, so the photo may be cut off." />
        ) : null}
      </Group>

      <Group
        title="Where"
        footer={`The position is where the phone was when it had its closest view, not the pothole itself. The pothole is a few metres ahead; the calibrated offset comes in a later step. ${ROADS_CREDIT}.`}
      >
        <Row
          label="Repair priority"
          value={ROAD_PRIORITY[road?.cls ?? 'unknown']}
          detail="From the road type only: main roads High, secondary Medium, local roads and lanes Low"
        />
        {road ? (
          <Row
            label={road.name ?? ROAD_LABEL[road.cls]}
            detail={road.cls === 'unknown' ? 'No mapped road within 30 m' : `${ROAD_LABEL[road.cls]} · ${road.distanceM} m from the GPS point`}
            accessory={<View style={[styles.roadDot, { backgroundColor: ROAD_COLOR[road.cls] }]} />}
          />
        ) : null}
        {where ? (
          <Row
            label={formatCoord(where)}
            detail={`GPS ±${p.gps_accuracy_m != null ? Math.round(p.gps_accuracy_m) : '?'} m · ${GPS_METHOD[p.gps_method] ?? p.gps_method}`}
            onPress={() => Linking.openURL(googleMapsUrl(where))}
          />
        ) : (
          <Row label="No GPS position" detail={GPS_METHOD.none} />
        )}
        {p.speed_mps != null ? <Row label="Speed (GPS)" value={`${Math.round(p.speed_mps * 3.6)} km/h`} /> : null}
        {p.course_deg != null ? <Row label="Riding direction (GPS)" value={`${Math.round(p.course_deg)}°`} /> : null}
        {where ? (
          <Row
            icon="map"
            iconTint={color.info}
            label="Show on the ride map"
            onPress={() => {
              const href = { pathname: '/map', params: { folder: ride.folder, focus: String(p.id), n: String(Date.now()) } } as const;
              // Opened from the map: go back to that map, not a second one on top of it.
              if (fromMap) router.dismissTo(href);
              else router.navigate(href);
            }}
          />
        ) : null}
      </Group>

      {p.depth ? (
        !p.depth.issue && p.depth.typical_cm != null && p.depth.deep_cm != null ? (
          <Group
            title="Depth from the video (test)"
            footer={`Worked out from how the hole moves against the road in ${p.depth.frames ?? 0} video frames, with the camera ${Math.round(p.depth.height_cm ?? 0)} cm above the road (${p.depth.height_from ?? 'unknown'}). A wrong height makes the depth wrong by the same share. Plain road can read up to about 1.5 cm, and a hole with water reads only to the water. Not checked with a ruler yet.`}
          >
            <Row
              label="Deep part"
              value={p.depth.deep_cm < 1.5 ? 'Nearly flat' : `${p.depth.deep_cm.toFixed(1)} cm`}
              detail="9 of 10 points in the box are shallower than this"
            />
            <Row
              label="Typical depth"
              value={`${p.depth.typical_cm.toFixed(1)} cm`}
              detail={`Single frames: ${p.depth.low_cm?.toFixed(1)} to ${p.depth.high_cm?.toFixed(1)} cm`}
            />
            {p.depth.beside_left_cm != null || p.depth.beside_right_cm != null ? (
              <Row
                label="Road beside it (should be near 0)"
                value={[p.depth.beside_left_cm, p.depth.beside_right_cm]
                  .filter((v): v is number => v != null)
                  .map((v) => v.toFixed(1))
                  .join(' and ')
                  .concat(' cm')}
              />
            ) : null}
          </Group>
        ) : (
          <Group title="No depth from the video" footer="No depth is guessed.">
            <Row
              label="Reason"
              detail={p.depth.issue ?? 'The camera height is not set. Set it on the Vehicles tab before the next ride.'}
            />
          </Group>
        )
      ) : null}

      {repair ? (
        <Group
          title="Repair material (estimate)"
          footer="Area from the camera × typical depth from the video × compacted density. The typical depth is read in the middle of the hole, so this is more likely too much than too little. Waste is not added."
        >
          <Row label="Volume" value={formatLitres(repair.volumeL)} />
          <Row
            label={mix?.name ?? 'Material'}
            value={repair.massKg != null ? formatKg(repair.massKg) : '—'}
            detail={
              repair.massKg != null && mix
                ? `${mix.densityKgM3} kg/m³${mix.source ? `, ${mix.source}` : ', source not noted'}`
                : 'Enter the density of the mix on the Materials tab'
            }
          />
        </Group>
      ) : null}

      {p.lidar ? (
        p.lidar.max_depth_cm != null ? (
          <Group
            title="Depth from the LiDAR (test)"
            footer={`Middle value of the ${p.lidar.frames_used} closest usable frames (${p.lidar.frames_usable} of ${p.lidar.frames_tried} frames gave a depth). Depth is measured from the road surface around the box. Not checked against a tape yet.`}
          >
            <Row
              label="Deepest part"
              value={`${p.lidar.max_depth_cm.toFixed(1)} cm`}
              detail={`Between ${p.lidar.depth_low_cm?.toFixed(1)} and ${p.lidar.depth_high_cm?.toFixed(1)} cm in those frames`}
            />
            <Row label="Average depth" value={`${p.lidar.mean_depth_cm?.toFixed(1)} cm`} />
            <Row
              label="Length × width of the dip"
              value={`${Math.round(p.lidar.length_cm ?? 0)} × ${Math.round(p.lidar.width_cm ?? 0)} cm`}
            />
            <Row label="Area of the dip" value={`${((p.lidar.area_cm2 ?? 0) / 10000).toFixed(2)} m²`} />
            <Row label="Volume" value={`${p.lidar.volume_l?.toFixed(1)} litres`} />
            <Row
              label="Distance when measured"
              value={`${p.lidar.distance_m?.toFixed(1)} m`}
              detail={`Road surface noise ${p.lidar.noise_cm?.toFixed(1)} cm · camera height read as ${Math.round(p.lidar.camera_height_cm ?? 0)} cm`}
            />
          </Group>
        ) : (
          <Group title="No LiDAR depth" footer={`${p.lidar.frames_tried} frames tried. No depth is guessed.`}>
            <Row label="Main reason" detail={p.lidar.main_issue ?? 'Unknown'} />
          </Group>
        )
      ) : null}

      {p.size ? (
        <Group
          title="Size from the camera (test)"
          footer={`From the box at the closest clear view, on a flat road, with the saved camera height (${p.size.calibration ?? 'not recorded'}). The box includes some margin. Not checked against a tape yet. Small 10-20 cm, medium 20-45 cm, large 45-75 cm average diameter (FAA, n.d.).`}
        >
          <Row
            label="Size category"
            value={p.size.issue ? 'Not usable' : p.size.category[0].toUpperCase() + p.size.category.slice(1)}
            detail={p.size.issue ? `Box ${p.size.issue}` : `Average diameter ${Math.round(p.size.mean_cm)} cm`}
          />
          <Row label="Length × width" value={`${Math.round(p.size.length_cm)} × ${Math.round(p.size.width_cm)} cm`} />
          <Row label="Area (ellipse in the box)" value={`${(p.size.area_cm2 / 10000).toFixed(2)} m²`} />
          <Row label="Distance when measured" value={`${p.size.distance_m.toFixed(1)} m`} />
        </Group>
      ) : !isPothole ? null : (
        <Group
          title="No size"
          footer="The vehicle was not calibrated when this ride was recorded (Vehicles tab: camera height and tilt), or the ride is older than the size test. No size is guessed."
        >
          <Row label="Length × width" value="—" />
        </Group>
      )}
    </ScrollView>
  );
}

const styles = StyleSheet.create({
  photo: { width: '100%', height: 260, borderRadius: radius.lg, backgroundColor: color.surface },
  noPhoto: { alignItems: 'center', justifyContent: 'center', padding: space.lg },
  roadDot: { width: 12, height: 12, borderRadius: 6 },
});
