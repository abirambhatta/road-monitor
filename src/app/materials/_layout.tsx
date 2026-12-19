import { Stack } from 'expo-router';

import { stackScreenOptions } from '../../components/stackOptions';

export default function MaterialsLayout() {
  return (
    <Stack screenOptions={stackScreenOptions}>
      <Stack.Screen name="index" options={{ title: 'Material required' }} />
      <Stack.Screen name="lidar" options={{ title: 'LiDAR depth test', headerTransparent: true }} />
    </Stack>
  );
}
