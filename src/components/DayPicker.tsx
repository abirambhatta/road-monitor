import { SymbolView } from 'expo-symbols';
import { useMemo, useState } from 'react';
import { Modal, Pressable, StyleSheet, Text, View, type StyleProp, type ViewStyle } from 'react-native';

import { dayLabel, monthLabel, todayKey } from '../state/rides';
import { color, font, radius, space, type } from '../theme';

const WEEK = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];

/**
 * Picks one day that has rides. The bar shows the day with arrows to the previous / next ride day;
 * tapping the date opens a month calendar where days with rides carry their pothole count.
 * `days` are "YYYY-MM-DD", newest first.
 */
export function DayPicker({
  days,
  day,
  onChange,
  counts,
  style,
  allLabel,
  onClear,
}: {
  days: string[];
  day: string | null;
  onChange: (day: string) => void;
  /** Potholes per day, shown under the date in the calendar. */
  counts?: Record<string, number>;
  style?: StyleProp<ViewStyle>;
  /** Text when no day is picked and all of them are shown (History). */
  allLabel?: string;
  /** Go back to all days. */
  onClear?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const i = day ? days.indexOf(day) : -1;
  const older = i >= 0 && i < days.length - 1 ? days[i + 1] : !day && allLabel ? (days[0] ?? null) : null;
  const newer = i > 0 ? days[i - 1] : null;

  return (
    <View style={[styles.bar, style]}>
      <Pressable
        disabled={!older}
        onPress={() => older && onChange(older)}
        style={styles.arrow}
        accessibilityLabel="Previous ride day"
        hitSlop={8}
      >
        <SymbolView name="chevron.left" size={16} weight="semibold" tintColor={older ? color.accent : color.textFaint} />
      </Pressable>
      <Pressable onPress={() => setOpen(true)} style={styles.date} accessibilityLabel="Pick a date">
        <SymbolView name="calendar" size={15} tintColor={color.accent} />
        <Text style={styles.dateText}>{day ? dayLabel(day) : days.length > 0 && allLabel ? allLabel : 'No rides yet'}</Text>
        <SymbolView name="chevron.down" size={11} weight="semibold" tintColor={color.textMuted} />
      </Pressable>
      {day && onClear ? (
        <Pressable onPress={onClear} style={styles.arrow} accessibilityLabel="Show all days">
          <SymbolView name="xmark.circle.fill" size={17} tintColor={color.textMuted} />
        </Pressable>
      ) : null}
      <Pressable
        disabled={!newer}
        onPress={() => newer && onChange(newer)}
        style={styles.arrow}
        accessibilityLabel="Next ride day"
        hitSlop={8}
      >
        <SymbolView name="chevron.right" size={16} weight="semibold" tintColor={newer ? color.accent : color.textFaint} />
      </Pressable>

      <Modal visible={open} transparent animationType="fade" onRequestClose={() => setOpen(false)}>
        <Pressable style={styles.backdrop} onPress={() => setOpen(false)}>
          {/* Inner Pressable stops taps on the calendar closing it */}
          <Pressable style={styles.sheet} onPress={() => {}}>
            <Calendar
              days={days}
              day={day}
              counts={counts}
              onPick={(d) => {
                onChange(d);
                setOpen(false);
              }}
            />
          </Pressable>
        </Pressable>
      </Modal>
    </View>
  );
}

function Calendar({
  days,
  day,
  counts,
  onPick,
}: {
  days: string[];
  day: string | null;
  counts?: Record<string, number>;
  onPick: (day: string) => void;
}) {
  const start = day ?? days[0] ?? todayKey();
  const [ym, setYm] = useState(() => ({ y: Number(start.slice(0, 4)), m: Number(start.slice(5, 7)) - 1 }));
  const has = useMemo(() => new Set(days), [days]);
  const today = todayKey();

  // Monday-first grid of the month, padded with blanks.
  const cells = useMemo(() => {
    const first = new Date(ym.y, ym.m, 1);
    const lead = (first.getDay() + 6) % 7;
    const n = new Date(ym.y, ym.m + 1, 0).getDate();
    const out: (string | null)[] = Array.from({ length: lead }, () => null);
    for (let d = 1; d <= n; d++) {
      out.push(`${ym.y}-${String(ym.m + 1).padStart(2, '0')}-${String(d).padStart(2, '0')}`);
    }
    while (out.length % 7) out.push(null);
    return out;
  }, [ym]);

  const prefix = `${ym.y}-${String(ym.m + 1).padStart(2, '0')}`;
  const inMonth = days.filter((d) => d.startsWith(prefix)).length;
  const shift = (k: number) => setYm(({ y, m }) => ({ y: m + k < 0 ? y - 1 : m + k > 11 ? y + 1 : y, m: (m + k + 12) % 12 }));

  return (
    <View style={styles.cal}>
      <View style={styles.calHead}>
        <Pressable onPress={() => shift(-1)} hitSlop={10} accessibilityLabel="Previous month">
          <SymbolView name="chevron.left" size={16} weight="semibold" tintColor={color.accent} />
        </Pressable>
        <View style={styles.calTitleWrap}>
          <Text style={styles.calTitle}>{monthLabel(ym.y, ym.m)}</Text>
          <Text style={styles.calSub}>
            {inMonth === 0 ? 'No rides this month' : `${inMonth} day${inMonth === 1 ? '' : 's'} with rides`}
          </Text>
        </View>
        <Pressable onPress={() => shift(1)} hitSlop={10} accessibilityLabel="Next month">
          <SymbolView name="chevron.right" size={16} weight="semibold" tintColor={color.accent} />
        </Pressable>
      </View>
      <View style={styles.grid}>
        {WEEK.map((w, k) => (
          <Text key={`w${k}`} style={[styles.cell, styles.week]}>
            {w}
          </Text>
        ))}
        {cells.map((c, k) => {
          if (!c) return <View key={`b${k}`} style={styles.cell} />;
          const ride = has.has(c);
          const sel = c === day;
          const n = counts?.[c];
          return (
            <Pressable
              key={c}
              disabled={!ride}
              onPress={() => onPick(c)}
              style={[styles.cell, styles.dayCell, ride && styles.rideCell, sel && styles.selCell]}
              accessibilityLabel={`${dayLabel(c)}${ride ? `, ${n ?? 0} potholes` : ', no rides'}`}
            >
              <Text
                style={[
                  styles.dayNum,
                  !ride && styles.dayNumOff,
                  c === today && styles.today,
                  sel && styles.dayNumSel,
                ]}
              >
                {Number(c.slice(8))}
              </Text>
              {ride ? <Text style={[styles.count, sel && styles.dayNumSel]}>{n ? `${n}●` : '·'}</Text> : null}
            </Pressable>
          );
        })}
      </View>
      {days.length > 0 ? (
        <Pressable onPress={() => onPick(days[0])} style={styles.latest}>
          <Text style={styles.latestText}>Latest ride day: {dayLabel(days[0])}</Text>
        </Pressable>
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  bar: {
    flexDirection: 'row',
    alignItems: 'center',
    backgroundColor: color.surface,
    borderRadius: radius.lg,
    height: 44,
  },
  arrow: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
  date: { flex: 1, flexDirection: 'row', alignItems: 'center', justifyContent: 'center', gap: space.sm, height: 44 },
  dateText: { ...type.headline, color: color.text },
  backdrop: { flex: 1, backgroundColor: 'rgba(0,0,0,0.55)', justifyContent: 'center', padding: space.lg },
  sheet: {
    alignSelf: 'center',
    width: '100%',
    maxWidth: 380,
    backgroundColor: color.surfaceRaised,
    borderRadius: 20,
    padding: space.lg,
  },
  cal: { gap: space.md },
  calHead: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' },
  calTitleWrap: { alignItems: 'center' },
  calTitle: { ...type.headline, color: color.text },
  calSub: { ...type.caption, color: color.textMuted },
  grid: { flexDirection: 'row', flexWrap: 'wrap' },
  cell: { width: `${100 / 7}%`, height: 46, alignItems: 'center', justifyContent: 'center' },
  week: { ...type.label, color: color.textFaint, height: 22, textAlign: 'center' },
  dayCell: { borderRadius: radius.md },
  rideCell: { backgroundColor: 'rgba(242,182,50,0.10)' },
  selCell: { backgroundColor: color.accent },
  dayNum: { fontSize: 16, color: color.text, fontVariant: ['tabular-nums'] },
  dayNumOff: { color: color.textFaint },
  dayNumSel: { color: color.accentInk, fontWeight: '700' },
  today: { textDecorationLine: 'underline' },
  count: { fontSize: 10, color: color.danger, fontFamily: font.mono },
  latest: { alignItems: 'center', paddingTop: space.xs },
  latestText: { ...type.footnote, color: color.accent },
});
