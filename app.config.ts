import type { ConfigContext, ExpoConfig } from 'expo/config';

// Extends app.json. The Google Maps iOS key is read from the environment at
// build time (a GitHub Actions secret), so it's never stored in the repo.
// Without a key, the react-native-maps plugin isn't added, Google Maps isn't
// linked, and the Map tab shows a "not configured" state instead of crashing.
// One iPhone app per measuring method, so they can be installed side by side (a free Apple ID allows three
// sideloaded apps at a time). Each has its own name, bundle ID, icon and data. APP_VARIANT is chosen when the
// GitHub build is started; empty = the normal app (camera size).
const VARIANTS: Record<string, { name: string; id: string; icon: string; lidarDepth: boolean }> = {
  // The model and the LiDAR depth camera together on the Inspect screen.
  lidar: { name: 'RM LiDAR', id: 'lidar', icon: './assets/icon-lidar.png', lidarDepth: true },
};

export default ({ config }: ConfigContext): ExpoConfig => {
  const googleMapsKey = process.env.GOOGLE_MAPS_IOS_API_KEY?.trim();

  const wanted = process.env.APP_VARIANT?.trim() || 'camera';
  const variant = VARIANTS[wanted];
  if (!variant && wanted !== 'camera') throw new Error(`Unknown APP_VARIANT "${wanted}"`);

  return {
    ...config,
    name: variant?.name ?? config.name ?? 'Road Monitor',
    ...(variant
      ? {
          icon: variant.icon,
          scheme: `roadmonitor-${variant.id}`,
          ios: {
            ...config.ios,
            bundleIdentifier: `${config.ios?.bundleIdentifier}.${variant.id}`,
            // Read by RoadDetectorView.lidarApp.
            infoPlist: { ...config.ios?.infoPlist, RMLidarDepth: variant.lidarDepth },
          },
        }
      : {}),
    slug: config.slug ?? 'road-monitor',
    plugins: [
      ...(config.plugins ?? []),
      ...(googleMapsKey
        ? ([['react-native-maps', { iosGoogleMapsApiKey: googleMapsKey }]] as ExpoConfig['plugins'] & object)
        : []),
    ],
    extra: {
      ...config.extra,
      googleMapsEnabled: Boolean(googleMapsKey),
    },
  };
};
