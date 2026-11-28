import { GlassContainer, GlassView, isGlassEffectAPIAvailable, isLiquidGlassAvailable } from 'expo-glass-effect';
import type { ReactNode } from 'react';
import { Platform, Pressable, StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native';

// Liquid Glass (iOS 26+). Apple's guidance: glass belongs to the control layer
// that floats above content (here, the camera), not to the content itself, and
// glass shouldn't be stacked on glass. Older iOS versions and Android get a
// translucent dark fallback with the same shape.
export const LIQUID_GLASS =
  Platform.OS === 'ios' && isLiquidGlassAvailable() && isGlassEffectAPIAvailable();

export function Glass({
  style,
  children,
  tint,
  interactive,
  clear,
}: {
  style?: StyleProp<ViewStyle>;
  children?: ReactNode;
  tint?: string;
  interactive?: boolean;
  clear?: boolean;
}) {
  if (LIQUID_GLASS) {
    return (
      <GlassView
        glassEffectStyle={clear ? 'clear' : 'regular'}
        tintColor={tint}
        isInteractive={interactive}
        colorScheme="dark"
        style={style}
      >
        {children}
      </GlassView>
    );
  }
  return <View style={[styles.fallback, tint ? { backgroundColor: tint } : null, style]}>{children}</View>;
}

/** Lets neighbouring glass shapes blend into each other (iOS 26+). */
export function GlassGroup({
  style,
  spacing = 8,
  children,
}: {
  style?: StyleProp<ViewStyle>;
  spacing?: number;
  children?: ReactNode;
}) {
  if (LIQUID_GLASS) {
    return (
      <GlassContainer spacing={spacing} style={style}>
        {children}
      </GlassContainer>
    );
  }
  return <View style={style}>{children}</View>;
}

/** A tappable glass shape. */
export function GlassButton({
  onPress,
  style,
  children,
  tint,
  accessibilityLabel,
}: {
  onPress: () => void;
  style?: StyleProp<ViewStyle>;
  children?: ReactNode;
  tint?: string;
  accessibilityLabel?: string;
}) {
  return (
    <Pressable
      onPress={onPress}
      accessibilityRole="button"
      accessibilityLabel={accessibilityLabel}
      hitSlop={8}
      style={({ pressed }) => [pressed && !LIQUID_GLASS && styles.pressed]}
    >
      <Glass interactive tint={tint} style={style}>
        {children}
      </Glass>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  fallback: {
    backgroundColor: 'rgba(18,20,23,0.74)',
    borderWidth: StyleSheet.hairlineWidth,
    borderColor: 'rgba(255,255,255,0.14)',
  },
  pressed: { opacity: 0.75 },
});
