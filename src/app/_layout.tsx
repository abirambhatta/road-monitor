import { NativeTabs } from 'expo-router/native-tabs';
import { StatusBar } from 'expo-status-bar';

import { useRecording } from '../state/recording';
import { color } from '../theme';

export default function RootLayout() {
  // While recording, the camera gets the whole screen: no tab bar, no status bar.
  const recording = useRecording();
  return (
    <>
      <StatusBar style="light" hidden={recording} animated />
      <NativeTabs tintColor={color.accent} minimizeBehavior="never" hidden={recording}>
        <NativeTabs.Trigger name="index">
          <NativeTabs.Trigger.Icon sf={{ default: 'camera.viewfinder', selected: 'camera.viewfinder' }} />
          <NativeTabs.Trigger.Label>Inspect</NativeTabs.Trigger.Label>
        </NativeTabs.Trigger>
        <NativeTabs.Trigger name="map">
          <NativeTabs.Trigger.Icon sf={{ default: 'map', selected: 'map.fill' }} />
          <NativeTabs.Trigger.Label>Map</NativeTabs.Trigger.Label>
        </NativeTabs.Trigger>
        <NativeTabs.Trigger name="history">
          <NativeTabs.Trigger.Icon sf={{ default: 'list.bullet.rectangle', selected: 'list.bullet.rectangle.fill' }} />
          <NativeTabs.Trigger.Label>History</NativeTabs.Trigger.Label>
        </NativeTabs.Trigger>
        <NativeTabs.Trigger name="materials">
          <NativeTabs.Trigger.Icon sf={{ default: 'shippingbox', selected: 'shippingbox.fill' }} />
          <NativeTabs.Trigger.Label>Materials</NativeTabs.Trigger.Label>
        </NativeTabs.Trigger>
        <NativeTabs.Trigger name="vehicles">
          <NativeTabs.Trigger.Icon sf={{ default: 'car', selected: 'car.fill' }} />
          <NativeTabs.Trigger.Label>Vehicles</NativeTabs.Trigger.Label>
        </NativeTabs.Trigger>
      </NativeTabs>
    </>
  );
}
