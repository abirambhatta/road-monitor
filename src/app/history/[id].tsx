import { Stack, useLocalSearchParams } from 'expo-router';
import { SymbolView } from 'expo-symbols';
import { Linking, ScrollView, StyleSheet, Text, View } from 'react-native';

import { ClassBadge, DemoBanner, EmptyState, Group, ProvenanceTag, Row, ui, useContentStyle } from '../../components/ui';
import { findDetection, findVehicle } from '../../data/demo';
import {
  formatCoord,
  formatDate,
  formatPercent,
  formatQuantity,
  formatTime,
  googleMapsUrl,
  isPothole,
  SURFACE_LABEL,
} from '../../domain/format';
import type { Quantity } from '../../domain/types';
import { color, radius, space, type } from '../../theme';

export default function DetectionDetail() {
  const { id } = useLocalSearchParams<{ id: string }>();
  const d = id ? findDetection(id) : undefined;
  const content = useContentStyle();

  if (!d) {
    return (
      <View style={ui.screen}>
        <Stack.Screen options={{ title: 'Not found' }} />
        <EmptyState symbol="questionmark.circle" title="This detection doesn't exist" />
      </View>
    );
  }

  const vehicle = findVehicle(d.vehicleProfileId);
  const pothole = isPothole(d.cls);

  return (
    <ScrollView style={ui.screen} contentContainerStyle={content} contentInsetAdjustmentBehavior="automatic">
      <Stack.Screen options={{ title: d.id }} />

      <View style={styles.hero}>
        <ClassBadge cls={d.cls} size="lg" />
        <Text style={ui.footnote}>
          {formatDate(d.detectedAt)} at {formatTime(d.detectedAt)} · detector confidence {formatPercent(d.confidence)}
        </Text>
      </View>

      <DemoBanner />

      {/* Frame placeholder */}
      <View style={styles.frame}>
        <SymbolView name="photo" size={26} tintColor={color.textFaint} weight="light" />
        <Text style={ui.footnote}>No camera frame stored for demo records</Text>
      </View>

      <Group title="Overview">
        <Row icon="exclamationmark.triangle.fill" iconTint={color.danger} label="Class" value={pothole ? 'Pothole' : 'Look-alike (not a pothole)'} />
        <Row icon="cpu" iconTint="#5E5CE6" label="Detector confidence" value={formatPercent(d.confidence)} accessory={<ProvenanceTag provenance="estimate" />} />
        <Row
          icon="road.lanes"
          iconTint="#8E8E93"
          label="Road surface"
          value={`${SURFACE_LABEL[d.surface.type]}${d.surface.confidence != null ? ` · ${formatPercent(d.surface.confidence)}` : ''}`}
          accessory={<ProvenanceTag provenance={d.surface.type === 'unknown' ? 'unavailable' : 'estimate'} />}
        />
        <Row icon="scooter" iconTint={color.teal} label="Vehicle" value={vehicle ? `${vehicle.name} · ${vehicle.calibrated ? 'calibrated' : 'not calibrated'}` : '—'} />
      </Group>

      <Group title="Location">
        <Row icon="mappin.and.ellipse" iconTint="#FF3B30" label="Coordinates" value={formatCoord(d.location)} mono />
        <Row icon="location.circle.fill" iconTint="#0A84FF" label="GPS accuracy" value={d.location.accuracyM != null ? `±${d.location.accuracyM} m` : '—'} />
        <Row icon="map.fill" iconTint="#30D158" label="Open in Google Maps" onPress={() => Linking.openURL(googleMapsUrl(d.location))} />
      </Group>

      {pothole ? (
        <>
          <Group title="Size and depth" footer="Values appear only after the measurement method is validated against hand-measured potholes.">
            <QuantityRow label="Length" q={d.measurements.length} />
            <QuantityRow label="Width" q={d.measurements.width} />
            <QuantityRow label="Surface area" q={d.measurements.area} />
            <QuantityRow label="Depth" q={d.measurements.depth} />
            <QuantityRow label="Volume" q={d.measurements.volume} />
          </Group>

          <Group title="Repair estimate">
            <Row icon="hammer.fill" iconTint="#FF9F0A" label="Repair method" value={d.repair.method ?? 'Not selected'} detail={d.repair.note} />
            <Row icon="shippingbox.fill" iconTint="#AC8E68" label="Material" value={d.repair.material ?? '—'} />
            <QuantityRow label="Quantity" q={d.repair.quantity} />
          </Group>

          <Group title="Cost" footer="Material cost only. Labour, transport and equipment aren't included.">
            <QuantityRow label="Material cost" q={d.cost.materialCostNpr} warn={d.cost.priceRecordId == null} />
            <Row icon="doc.text.fill" iconTint="#64D2FF" label="Price source" value={d.cost.priceRecordId ?? 'None'} />
          </Group>
        </>
      ) : (
        <Group title="Repair estimate" footer="Look-alikes are recorded so they can be reviewed, but they're never measured or costed as potholes.">
          <Row icon="checkmark.seal.fill" iconTint={color.ok} label="Status" value="Not a pothole: no estimate" />
        </Group>
      )}

      <Text style={[ui.footnote, styles.disclaimer]}>
        Decision-support prototype. Estimates don&apos;t replace a professional road survey.
      </Text>
    </ScrollView>
  );
}

function QuantityRow({ label, q, warn }: { label: string; q: Quantity; warn?: boolean }) {
  return (
    <Row
      label={label}
      detail={q.note}
      value={formatQuantity(q)}
      accessory={
        warn ? (
          <View style={styles.warn}>
            <Text style={styles.warnText}>Price missing</Text>
          </View>
        ) : (
          <ProvenanceTag provenance={q.provenance} />
        )
      }
    />
  );
}

const styles = StyleSheet.create({
  hero: { gap: space.xs, paddingHorizontal: space.xs },
  frame: {
    height: 150,
    borderRadius: radius.lg,
    backgroundColor: color.surface,
    alignItems: 'center',
    justifyContent: 'center',
    gap: space.sm,
  },
  warn: { borderRadius: radius.sm, paddingHorizontal: 6, paddingVertical: 2, backgroundColor: 'rgba(229,101,75,0.16)' },
  warnText: { ...type.label, fontSize: 10, color: color.danger },
  disclaimer: { textAlign: 'center', color: color.textFaint },
});
