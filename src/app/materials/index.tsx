import { router } from 'expo-router';
import { useState } from 'react';
import { Pressable, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';

import { Group, Row, ui, useContentStyle } from '../../components/ui';
import { isUnsure } from '../../domain/priority';
import { formatKg, formatLitres, repairFor } from '../../domain/repair';
import { useRideDays, useRideDetails } from '../../state/rides';
import { updateSetup, useSetup } from '../../state/setup';
import { color, font, radius, space, type } from '../../theme';

const MATERIALS = ['Cold-mix asphalt', 'Hot-mix asphalt', 'Aggregate / base'] as const;

/** Reads a typed number; empty or invalid → null. */
const num = (s: string) => {
  const v = Number(s.replace(',', '.'));
  return s.trim() !== '' && Number.isFinite(v) && v >= 0 ? v : null;
};

/**
 * Material required to fill a pothole: volume × density, plus an allowance for compaction and waste
 * (project brief §5.8). The calculator takes sizes typed in from a tape measure; the chosen mix is also used
 * for the potholes the app measured itself. The density and allowance must come from the material's specification. Nothing
 * is filled in for the user.
 */
export default function MaterialsScreen() {
  const content = useContentStyle();
  const { mix } = useSetup();
  const { day, dayRides } = useRideDays();
  const { details } = useRideDetails(dayRides);
  const [source, setSource] = useState('');
  const [material, setMaterial] = useState<(typeof MATERIALS)[number]>(MATERIALS[0]);
  const [lengthCm, setLength] = useState('');
  const [widthCm, setWidth] = useState('');
  const [depthCm, setDepth] = useState('');
  const [density, setDensity] = useState('');
  const [extraPct, setExtra] = useState('');

  const L = num(lengthCm), W = num(widthCm), D = num(depthCm), rho = num(density), x = num(extraPct);
  // Box volume: length × width × depth. Real potholes are not box-shaped, so this is an upper bound.
  const volumeM3 = L != null && W != null && D != null ? (L / 100) * (W / 100) * (D / 100) : null;
  const placedM3 = volumeM3 != null ? volumeM3 * (1 + (x ?? 0) / 100) : null;
  const massKg = placedM3 != null && rho != null ? placedM3 * rho : null;

  // The latest day with rides; records seen only briefly are left out.
  const potholes = dayRides.flatMap((r) => details?.[r.folder]?.potholes ?? []).filter((p) => !isUnsure(p));
  const repairs = potholes.map((p) => repairFor(p, mix)).filter((r) => r != null);
  const litres = repairs.reduce((n, r) => n + r.volumeL, 0);
  const applyMix = () => {
    if (rho != null && rho > 0) updateSetup((s) => ({ ...s, mix: { name: material, densityKgM3: rho, source: source.trim() } }));
  };

  return (
    <ScrollView
      style={ui.screen}
      contentContainerStyle={content}
      contentInsetAdjustmentBehavior="automatic"
      keyboardDismissMode="interactive"
    >
      <View style={styles.result}>
        <Text style={styles.resultLabel}>{material} required</Text>
        <Text style={styles.resultValue}>
          {massKg != null ? `${massKg < 10 ? massKg.toFixed(1) : Math.round(massKg)} kg` : '—'}
        </Text>
        <Text style={styles.resultSub}>
          {volumeM3 == null
            ? 'Enter the pothole size below.'
            : `Hole ${fmtLitres(volumeM3)}${x ? `, ${fmtLitres(placedM3 as number)} with +${x}%` : ''}${rho == null ? ' · enter the density to get kg' : ''}`}
        </Text>
        <Text style={styles.calcNote}>Calculated from the numbers you entered.</Text>
      </View>

      <Group
        title="Pothole size (measured by hand)"
        footer="Box volume = length × width × depth. Potholes are not box-shaped, so this overestimates; use the average depth."
      >
        <Field label="Length" unit="cm" value={lengthCm} onChange={setLength} />
        <Field label="Width" unit="cm" value={widthCm} onChange={setWidth} />
        <Field label="Average depth" unit="cm" value={depthCm} onChange={setDepth} />
      </Group>

      <View style={styles.segment}>
        {MATERIALS.map((m) => (
          <Pressable key={m} onPress={() => setMaterial(m)} style={[styles.segItem, m === material && styles.segActive]}>
            <Text style={[styles.segText, m === material && styles.segTextActive]}>{m}</Text>
          </Pressable>
        ))}
      </View>

      <Group
        title="Material (from its specification)"
        footer="Density and the compaction / waste allowance are not filled in for you: take them from the material's specification sheet or the supplier, and note the source. They differ between materials and mixes."
      >
        <Field label="Compacted density" unit="kg/m³" value={density} onChange={setDensity} placeholder="from spec" />
        <Field label="Compaction + waste" unit="%" value={extraPct} onChange={setExtra} placeholder="from spec" />
        <View style={styles.field}>
          <Text style={styles.fieldLabel}>Source</Text>
          <TextInput
            value={source}
            onChangeText={setSource}
            placeholder="data sheet, supplier, date"
            placeholderTextColor={color.textFaint}
            style={[styles.input, styles.source]}
            returnKeyType="done"
            accessibilityLabel="Where the density comes from"
          />
        </View>
        <Row
          icon="checkmark.circle"
          iconTint={rho ? color.accent : color.textFaint}
          label="Use this mix for my potholes"
          detail={mix ? `Now: ${mix.name}, ${mix.densityKgM3} kg/m³${mix.source ? `, ${mix.source}` : ''}` : 'None set yet: enter the density first'}
          onPress={rho ? applyMix : undefined}
        />
      </Group>

      <Group
        title={day ? `Potholes of ${day}` : 'From your rides'}
        footer="Estimate from the camera size and the video depth, not checked with a tape yet. Potholes without both are not in the total, and waste is not added."
      >
        <Row label="Potholes found" value={String(potholes.length)} />
        <Row label="With size and depth" value={String(repairs.length)} />
        <Row label="Volume to fill" value={repairs.length ? formatLitres(litres) : '—'} />
        <Row
          label={mix?.name ?? 'Material'}
          value={repairs.length && mix ? formatKg((litres * mix.densityKgM3) / 1000) : '—'}
          detail={mix ? undefined : 'Set the mix above to get kg'}
        />
      </Group>

      <Group
        title="Experiment"
        footer="Tests whether the iPhone's LiDAR can measure a pothole's size and depth while the phone moves slowly. Check the numbers against a tape measure before trusting them."
      >
        <Row icon="dot.radiowaves.left.and.right" label="LiDAR depth test" onPress={() => router.push('/materials/lidar')} />
      </Group>
    </ScrollView>
  );
}

function fmtLitres(m3: number) {
  const l = m3 * 1000;
  return `${l < 10 ? l.toFixed(1) : Math.round(l)} L (${m3.toFixed(4)} m³)`;
}

function Field({
  label,
  unit,
  value,
  onChange,
  placeholder = '0',
}: {
  label: string;
  unit: string;
  value: string;
  onChange: (v: string) => void;
  placeholder?: string;
}) {
  return (
    <View style={styles.field}>
      <Text style={styles.fieldLabel}>{label}</Text>
      <TextInput
        value={value}
        onChangeText={onChange}
        keyboardType="decimal-pad"
        placeholder={placeholder}
        placeholderTextColor={color.textFaint}
        style={styles.input}
        returnKeyType="done"
        accessibilityLabel={`${label} in ${unit}`}
      />
      <Text style={styles.unit}>{unit}</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  result: { backgroundColor: color.surface, borderRadius: radius.lg, padding: space.lg, gap: 4 },
  resultLabel: { ...type.label, color: color.textMuted },
  resultValue: { fontFamily: font.mono, fontSize: 34, color: color.accent, fontVariant: ['tabular-nums'] },
  resultSub: { ...type.footnote, color: color.text },
  calcNote: { ...type.caption, color: color.textFaint },
  field: { flexDirection: 'row', alignItems: 'center', paddingHorizontal: space.lg, minHeight: 48, gap: space.sm },
  fieldLabel: { ...type.body, color: color.text, flex: 1 },
  input: {
    minWidth: 90,
    textAlign: 'right',
    fontFamily: font.mono,
    fontSize: 17,
    color: color.text,
    paddingVertical: space.sm,
  },
  source: { flex: 2, fontFamily: undefined, fontSize: 15 },
  unit: { ...type.footnote, color: color.textMuted, width: 48 },
  segment: { flexDirection: 'row', backgroundColor: color.surface, borderRadius: radius.md, padding: 3 },
  segItem: { flex: 1, paddingVertical: 8, borderRadius: radius.sm, alignItems: 'center' },
  segActive: { backgroundColor: color.surfaceRaised },
  segText: { ...type.footnote, color: color.textMuted, textAlign: 'center' },
  segTextActive: { color: color.text, fontWeight: '600' },
});
