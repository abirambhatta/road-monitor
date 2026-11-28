# Road Monitor

An iPhone app for finding potholes on Nepal's roads using the phone camera.
It's part of my BSc final year project: *AI-Based Intelligent Road Condition
Detection, Measurement and Repair Cost Estimation System*.

> **Status: early prototype.** The interface works (camera, GPS, all the
> screens), but there's no detection model in the app yet. The records you see
> in History and Map are demo data.

## The idea

Roads in Nepal are full of potholes, and also full of patches, manholes and
drain covers that look a lot like potholes from a moving vehicle. The plan:

1. Mount a phone on a scooter or car and record the road.
2. Detect potholes on the phone, and keep patches and other look-alikes
   separate so they're never counted as damage.
3. Tag every detection with its GPS location.
4. Estimate the size of each pothole, using LiDAR on iPhones that have it.
5. Give a rough repair cost from dated material prices with a named source.

No number is shown in the app unless there's a tested method or a real
source behind it. Until then it says "Not available".

## What works right now

- **Inspect:** live camera, GPS fix, distance and speed. Pressing Start hides
  the tab bar and status bar so the camera has the whole screen. The controls
  fade out after a few seconds; tap the screen to bring them back. The app
  stays in portrait, but the Inspect controls are drawn sideways (they follow
  the phone's motion sensor) because the phone sits in landscape on a
  handlebar mount.
- **Map:** detections on Google Maps. Without an API key it falls back to a
  list that opens each spot in the Google Maps app.
- **History:** detections grouped by day, with a detail page for each one.
- **Prices:** where sourced material prices will go. It's empty on purpose.
- **Vehicles:** camera height, angle and calibration status for each vehicle.

## Built with

- [Expo](https://expo.dev) SDK 58, React Native 0.88, TypeScript
- Expo Router with native tabs
- `expo-camera`, `expo-location`, `expo-sensors`, `expo-keep-awake`
- `react-native-maps` (Google Maps on iOS)
- `expo-glass-effect` for Liquid Glass controls on iOS 26 (older iOS versions
  get a plain translucent version)

## Running it

You need Node 24 (see `.nvmrc`) and npm.

```bash
npm ci
npx expo start
```

The app uses native modules, so it won't run in Expo Go. You need a
development build.

### Building for iPhone without a Mac

I don't have a Mac, so iOS builds run on GitHub Actions:

1. Go to **Actions → iOS unsigned IPA → Run workflow** and pick a build type:
   - **Debug** connects to `npx expo start --tunnel` on your computer, so code
     changes show up without rebuilding.
   - **Release** has everything bundled in. Use it for demos.
2. Download the `road-monitor-ios-…` artifact when the run finishes (it's
   kept for 7 days).
3. Install the `.ipa` with [Sideloadly](https://sideloadly.io) and a free
   Apple ID. Free-account installs expire after 7 days, so install it again
   when that happens.

### Google Maps key

Add a repository secret called `GOOGLE_MAPS_IOS_API_KEY`. The build reads it
from the environment, so the key never goes into the code. Without it the app
still builds; the Map tab just shows the list view.

### Android

There's an `Android APK` workflow, but I haven't tested Android yet. iOS
comes first.

## Project layout

```
src/
  app/          screens (one folder per tab; index.tsx is Inspect)
  components/   shared UI: rows, badges, glass wrappers
  domain/       data types and formatting
  data/         demo records
  state/        small shared state (e.g. "is recording")
  theme.ts      colours, spacing, text styles
```

## Branches

- `main`: the last version that was installed and tested on an iPhone
- `develop`: work in progress
- `feature/*`: one branch per feature, merged into `develop`

## Next steps

- Train a pothole detector on the RDD2022 dataset (mainly its India subset)
  plus footage I record on roads in Nepal, then run it on the phone
- Measure mode using the iPhone's LiDAR, checked against tape-measured
  potholes
- Repair cost estimates once sourced material prices are in
- Test properly on the road

## Author

Abiram Bhatta, BSc final year project, 2026.
