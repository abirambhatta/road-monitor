import { SymbolView } from 'expo-symbols';
import type { ReactNode } from 'react';
import { Image, Pressable, StyleSheet, Text, View } from 'react-native';

import type { PotholeRecord } from '../../modules/road-detector';
import { isUnsure, kindOf } from '../domain/priority';
import { formatKg, repairFor } from '../domain/repair';
import { ROAD_COLOR, ROAD_LABEL, ROAD_PRIORITY, type RoadMatch } from '../domain/roads';
import { videoTime } from '../state/rides';
import { useSetup } from '../state/setup';
import { color, font, radius, space, type } from '../theme';

/** One row of a rounded list whose rows are drawn one by one (FlatList / SectionList). */
export function ListRow({ first, last, children }: { first: boolean; last: boolean; children: ReactNode }) {
  return (
    <View style={[styles.item, first && styles.itemFirst, last && styles.itemLast]}>
      {children}
      {last ? null : <View style={styles.separator} />}
    </View>
  );
}

export function PotholeRow({
  p,
  onPress,
  rank,
  road,
}: {
  p: PotholeRecord;
  onPress: () => void;
  rank?: number;
  road?: RoadMatch;
}) {
  const { mix } = useSetup();
  const kg = repairFor(p, mix)?.massKg;
  const deep = p.depth && !p.depth.issue ? p.depth.deep_cm : undefined;
  return (
    <Pressable onPress={onPress} accessibilityRole="button" style={({ pressed }) => [styles.row, pressed && styles.pressed]}>
      {p.photoPath ? (
        <Image source={{ uri: `file://${p.photoPath}` }} style={styles.thumb} />
      ) : (
        <View style={[styles.thumb, styles.noThumb]}>
          <SymbolView name="photo" size={18} tintColor={color.textFaint} />
        </View>
      )}
      <View style={styles.main}>
        <Text style={styles.title}>
          {rank != null ? `${rank}. ` : ''}
          {isUnsure(p) ? `${kindOf(p)}?` : kindOf(p)} #{p.id}
          {deep != null ? <Text style={styles.depth}> · {deep < 1.5 ? 'nearly flat' : `≈${Math.round(deep)} cm deep`}</Text> : null}
        </Text>
        {road ? (
          <View style={styles.road}>
            <View style={[styles.roadDot, { backgroundColor: ROAD_COLOR[road.cls] }]} />
            <Text style={styles.roadText} numberOfLines={1}>
              {ROAD_PRIORITY[road.cls]} · {ROAD_LABEL[road.cls]}
              {road.name ? ` · ${road.name}` : ''}
            </Text>
          </View>
        ) : null}
        <Text style={styles.detail}>
          {videoTime(p.t_best)} in video · {Math.round(p.conf_best * 100)}% ·{' '}
          {p.lat != null && p.gps_accuracy_m != null ? `GPS ±${Math.round(p.gps_accuracy_m)} m` : 'no GPS'}
          {kg != null ? ` · ≈${formatKg(kg)}` : ''}
        </Text>
      </View>
      <SymbolView name="chevron.right" size={13} tintColor={color.textFaint} weight="semibold" />
    </Pressable>
  );
}

export function Stat({ value, label, tint }: { value: string; label: string; tint?: string }) {
  return (
    <View style={styles.stat}>
      <Text style={[styles.statValue, tint ? { color: tint } : null]} numberOfLines={1} adjustsFontSizeToFit>
        {value}
      </Text>
      <Text style={styles.statLabel}>{label}</Text>
    </View>
  );
}

export function Stats({ children }: { children: ReactNode }) {
  return <View style={styles.stats}>{children}</View>;
}

/** Two or three choices side by side; one is on. */
export function Segment<K extends string>({
  options,
  value,
  onChange,
}: {
  options: readonly (readonly [K, string])[];
  value: K;
  onChange: (k: K) => void;
}) {
  return (
    <View style={styles.segment}>
      {options.map(([k, label]) => (
        <Pressable
          key={k}
          onPress={() => onChange(k)}
          style={[styles.segItem, value === k && styles.segActive]}
          accessibilityRole="tab"
          accessibilityState={{ selected: value === k }}
        >
          <Text style={[styles.segText, value === k && styles.segTextActive]}>{label}</Text>
        </Pressable>
      ))}
    </View>
  );
}

const styles = StyleSheet.create({
  item: { backgroundColor: color.surface, overflow: 'hidden' },
  itemFirst: { borderTopLeftRadius: radius.lg, borderTopRightRadius: radius.lg },
  itemLast: { borderBottomLeftRadius: radius.lg, borderBottomRightRadius: radius.lg },
  separator: { height: StyleSheet.hairlineWidth, backgroundColor: color.line, marginLeft: space.lg },
  row: { flexDirection: 'row', alignItems: 'center', gap: space.md, paddingHorizontal: space.lg, paddingVertical: space.sm },
  pressed: { backgroundColor: color.surfaceRaised },
  thumb: { width: 56, height: 56, borderRadius: radius.md, backgroundColor: color.surfaceRaised },
  noThumb: { alignItems: 'center', justifyContent: 'center' },
  main: { flex: 1, gap: 2 },
  title: { ...type.body, color: color.text },
  depth: { color: color.textMuted },
  detail: { ...type.footnote, color: color.textMuted },
  road: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  roadDot: { width: 8, height: 8, borderRadius: 4 },
  roadText: { ...type.footnote, color: color.text, flexShrink: 1 },
  stats: { flexDirection: 'row', gap: space.sm },
  stat: { flex: 1, backgroundColor: color.surface, borderRadius: radius.lg, padding: space.md, gap: 2 },
  statValue: { fontFamily: font.mono, fontSize: 22, color: color.text, fontVariant: ['tabular-nums'] },
  statLabel: { ...type.label, color: color.textMuted },
  segment: { flexDirection: 'row', backgroundColor: color.surface, borderRadius: radius.md, padding: 3 },
  segItem: { flex: 1, minHeight: 38, borderRadius: radius.sm, alignItems: 'center', justifyContent: 'center' },
  segActive: { backgroundColor: color.surfaceRaised },
  segText: { ...type.footnote, color: color.textMuted },
  segTextActive: { color: color.text, fontWeight: '600' },
});
