import { requireNativeView, requireOptionalNativeModule } from 'expo';
import type { ComponentType, Ref } from 'react';
import type { NativeSyntheticEvent, ViewProps } from 'react-native';

/** Live status from the native view, about twice a second. */
export type DetectorStatus = {
  modelLoaded: boolean;
  modelName: string;
  modelError?: string;
  running: boolean;
  /** Frames checked by the model per second. */
  fps: number;
  /** Average time the model takes per frame, in ms. */
  inferenceMs: number;
  thermal: 'nominal' | 'fair' | 'serious' | 'critical' | 'unknown';
  /** Potholes counted this ride: tracked objects confirmed as pothole (each counted once). */
  potholes: number;
  /** Camera frame rate really in use (30 or 60). */
  cameraFps?: number;
  /** "checked-frames": the screen shows the frames the model checked, with their boxes; "live-preview": fallback. */
  display?: string;
  /** How late the picture on screen is behind the camera, in ms (smoothed). */
  lagMs?: number;
  recording: boolean;
  /** Video stabilisation really in use: off, standard, cinematic, cinematicExtended, cinematicExtendedEnhanced. */
  stabilization?: string;
  /** LiDAR depth, only in the "RM LiDAR" app. */
  lidar?: DetectorLidar;
  /** Mount check (test build): live tilt against the calibration. */
  mount?: MountStatus;
};

export type DetectorLidar = {
  /** The LiDAR depth camera is in use; false = the normal camera took over (see `error`). */
  on: boolean;
  /** Depth maps per second. */
  fps: number;
  format: string;
  /** Depth in the middle of the view (m); 0 = no reading there. */
  centreM: number;
  /** Share of the view with a depth reading (0-1). */
  valid: number;
  error?: string;
  /** RM LiDAR Wide only: true = 0.5x picture with LiDAR depth; false = it fell back to 1x (see `wideError`). */
  wide?: boolean;
  wideError?: string;
};

/** LiDAR measurement of a pothole (RM LiDAR app): medians over its closest usable frames. Not validated. */
export type PotholeLidar = {
  frames_tried: number;
  frames_usable: number;
  frames_used: number;
  /** Most common reason a frame gave no depth. */
  main_issue?: string;
  /** Missing when no frame gave a depth. */
  max_depth_cm?: number;
  mean_depth_cm?: number;
  /** Lowest and highest max depth over the frames used. */
  depth_low_cm?: number;
  depth_high_cm?: number;
  length_cm?: number;
  width_cm?: number;
  /** The dip's own outline, not the box. */
  area_cm2?: number;
  volume_l?: number;
  noise_cm?: number;
  distance_m?: number;
  camera_height_cm?: number;
};

/** Live tilt and lean (smoothed over about 2 s) against the calibration. Sizes follow the angle by themselves. */
export type MountStatus = {
  ready: boolean;
  tiltNowDeg?: number;
  leanNowDeg?: number;
  holding?: string;
  tiltDiffDeg?: number;
  leanDiffDeg?: number;
  /** The mount was clearly moved: tilt over 10° or lean over 15° away from the calibration for 10 s. */
  moved?: boolean;
  /** Where the camera height came from: "tape", "LiDAR", "A4 check", "not recorded" or "not calibrated". */
  sizing: string;
};

/** Camera size of a pothole box at its closest clear view (test build): flat road, no depth. Not validated. */
export type PotholeSize = {
  length_cm: number;
  width_cm: number;
  /** Mean of length and width: the "average diameter" used for the category. */
  mean_cm: number;
  /** Ellipse inside the box (π/4 · length · width). */
  area_cm2: number;
  distance_m: number;
  category: 'under 10 cm' | 'small' | 'medium' | 'large' | 'over 75 cm';
  /** Set when the size is not usable: box cut off by the frame edge, or too far away. */
  issue?: string;
  calibration?: string;
};

export type RecordingStopped =
  | { stopped: false }
  | { stopped: true; folder: string; cleanVideo: string; detections: string; frames: number; potholes: number };

export type RecordingFinished = {
  folder: string;
  cleanVideo?: string;
  boxedVideo?: string;
  savedToPhotos?: boolean;
  photosError?: string;
  potholes?: number;
  error?: string;
};

export type RoadDetectorViewProps = ViewProps & {
  /** Camera on (default true). Turn off when the screen isn't visible. */
  active?: boolean;
  /** AVCaptureDevice type name of the back lens. */
  lens?: string;
  focusLocked?: boolean;
  /** 'strong' (default) = the strongest stabilisation the camera offers; 'standard' = the light one. */
  stabilization?: 'strong' | 'standard';
  /** Lowest confidence shown and recorded (default 0.25). */
  confidence?: number;
  /** The phone is held with its top to the right, so the camera image is upside down. */
  upsideDown?: boolean;
  showBoxes?: boolean;
  /** Camera frames per second: 30 (default) or 60. Change only while not recording. */
  frameRate?: 30 | 60;
  /** Vehicle and calibration in use (JSON text); saved into ride.json as "setup" when a ride starts. */
  rideInfo?: string;
  /** Calibration for pothole sizes (JSON from `sizingInfo`); omit when the vehicle is not calibrated. */
  sizing?: string;
  onStatus?: (event: NativeSyntheticEvent<DetectorStatus>) => void;
  /** `waiting`: the boxed video was interrupted (app left the screen) and restarts when the app is back. */
  onExportProgress?: (event: NativeSyntheticEvent<{ progress: number; waiting?: boolean }>) => void;
  onRecordingFinished?: (event: NativeSyntheticEvent<RecordingFinished>) => void;
};

export type RoadDetectorHandle = {
  /** Starts recording the ride; resolves with the ride folder path. The native side records GPS itself
   *  (gps.jsonl, with course and heading) and writes one record + photo per pothole (potholes.jsonl). */
  startRecording(): Promise<string>;
  /** Stops; resolves once the clean video is saved. The boxed copy follows via onRecordingFinished. */
  stopRecording(): Promise<RecordingStopped>;
  /** A4 check: averages gravity for 1 s, then saves one camera frame as a photo. Not while recording. */
  takeSnapshot(): Promise<Snapshot>;
};

/** One camera frame saved for the A4 check, with what is needed to measure on it. */
export type Snapshot = {
  /** JPEG, turned upright when the phone was upside down (`flipped`). */
  path: string;
  /** Camera frame size in pixels (landscape, as the sensor gives it). */
  width: number;
  height: number;
  flipped: boolean;
  /** Gravity in the phone's own axes (g), averaged over 1 s before the photo. */
  gravity: [number, number, number];
  samples: number;
  /** How much the tilt moved during that second (degrees); large = the phone or vehicle moved. */
  spreadDeg: number;
  holding: string;
  /** Horizontal field of view of the camera format, before any stabilisation crop. */
  fovDeg: number;
  lens: string;
  stabilization: string;
  takenAt: string;
  /** The frame's own camera matrix (pixels), when the camera gives it. */
  intrinsics?: { fx: number; fy: number; cx: number; cy: number };
  /** Four-sided shapes found in the photo (corners as fractions of the photo, origin top left). */
  sheets?: SheetCandidate[];
};

/** A possible A4 sheet found in the photo: "bright" (bright patch traced), "bright-coarse" (not refined at full
 * size) or "vision" (Apple Vision rectangle). */
export type SheetCandidate = { corners: { x: number; y: number }[]; source: string; confidence: number };

/** A saved ride, as listed by the native module (newest first). */
export type RideSummary = {
  name: string;
  folder: string;
  started?: string;
  frameRate?: number;
  potholes: number;
  /** How many of them the app is not sure about (`isUnsure` in src/domain/priority.ts). From v0.18. */
  toCheck?: number;
  gpsFixes: number;
  /** Metres along the GPS track (fixes with accuracy <= 20 m only). */
  distanceM: number;
  durationS?: number;
  vehicleName?: string;
  /** False for rides recorded before pothole records existed (9 Dec 2026). */
  hasPotholeRecords: boolean;
  /** The recording itself (clean.mov) is there. */
  hasCleanVideo?: boolean;
  /** The copy with boxes drawn in (boxed.mp4) is there; missing if making it failed or was interrupted. */
  hasBoxedVideo?: boolean;
  /** Depths from the video have been worked out (depth.jsonl). */
  hasDepths?: boolean;
};

/** Depth of one pothole from the ride's own video (test, from 22 Dec 2026). Lengths without `_cm` are in camera
 *  heights; the `_cm` values are missing when the camera height was not known. */
export type PotholeVideoDepth = {
  /** Why there is no dependable depth; missing when there is one. */
  issue?: string;
  /** Middle depth of the points inside the box, and the depth of its deep part (90th percentile). */
  typical_cm?: number;
  deep_cm?: number;
  /** What the frames said on their own (middle half). */
  low_cm?: number;
  high_cm?: number;
  /** The same measurement on plain road left and right of the box: should be near 0. */
  beside_left_cm?: number;
  beside_right_cm?: number;
  height_cm?: number;
  height_from?: string;
  /** Camera height worked out from this pothole's video and the GPS speed. Rough: only a check on the saved height. */
  gps_height_cm?: number;
  typical?: number;
  frames?: number;
};

export type BoxedVideoResult = { boxedVideo: string; savedToPhotos: boolean; photosError?: string };

/** One pothole record from potholes.jsonl. Position is the phone's (no camera offset yet). */
export type PotholeRecord = {
  id: number;
  class: string;
  t_first: number;
  t_last: number;
  t_best: number;
  frames_seen: number;
  conf_best: number;
  view_clear?: boolean;
  lat?: number;
  lon?: number;
  gps_method: 'interpolated' | 'nearest' | 'none';
  gps_gap_s?: number;
  gps_accuracy_m?: number;
  course_deg?: number;
  speed_mps?: number;
  /** Largest up-down jolt (g) just after the pothole left the picture; only rides from v0.10 on. Not validated. */
  bump_g?: number;
  /** Camera size (test build, from 19 Dec 2026); missing when the vehicle was not calibrated. */
  size?: PotholeSize;
  /** LiDAR depth and size; only rides recorded with the RM LiDAR app. */
  lidar?: PotholeLidar;
  /** Depth from the ride's video, once it has been worked out. */
  depth?: PotholeVideoDepth;
  photo?: string;
  /** When the photo was taken; from 22 Dec 2026 it is the sharpest uncut view, not always the closest (t_best). */
  t_photo?: number;
  /** Full path of the photo on this phone, if the file exists. */
  photoPath?: string;
};

export type RideDetail = {
  name: string;
  folder: string;
  potholes: PotholeRecord[];
  /** Cracks, alligator cracks and manhole covers; from 29 Dec 2026. Same record, without size or depth. */
  others?: PotholeRecord[];
  track: { lat: number; lon: number; t?: number; accuracy?: number }[];
  meta?: Record<string, unknown>;
};

type NativeModuleShape = {
  /** From 20 Dec 2026. */
  lidarApp?(): boolean;
  /** From 21 Dec 2026. */
  lidarWideApp?(): boolean;
  availableLenses(): string[];
  modelInfo(): { loaded: boolean; name: string; classes: string[]; error?: string };
  listRides(): Promise<RideSummary[]>;
  readRide(folder: string): Promise<RideDetail>;
  deleteRide(folder: string): Promise<void>;
  loadSettings(): Promise<string | null>;
  saveSettings(json: string): Promise<void>;
  writeExport?(folder: string, name: string, text: string): Promise<string>;
  readTilt(seconds: number): Promise<TiltReading>;
  makeBoxedVideo(folder: string): Promise<BoxedVideoResult>;
  /** From 22 Dec 2026. */
  measureDepths?(folder: string): Promise<{ measured: number; potholes: number }>;
  addListener(
    event: 'onBoxedVideoProgress' | 'onDepthProgress',
    listener: (e: { folder: string; progress: number }) => void,
  ): { remove(): void };
};

/** Camera tilt from the motion sensors, averaged while the phone sits still in its mount. */
export type TiltReading =
  | { ok: true; tiltDownDeg: number; leanDeg: number; holding: string; samples: number; spreadDeg: number }
  | { ok: false; error: string };

const nativeModule = requireOptionalNativeModule<NativeModuleShape>('RoadDetector');

/** False in builds without the native module (e.g. Expo Go); the app then falls back to expo-camera. */
export const isRoadDetectorAvailable = nativeModule != null;

export const RoadDetectorView: ComponentType<RoadDetectorViewProps & { ref?: Ref<RoadDetectorHandle> }> | null =
  nativeModule ? requireNativeView('RoadDetector') : null;

/** True in the "RM LiDAR" app: the camera is the LiDAR depth camera, so lens, 60 fps and stabilisation are fixed. */
export function isLidarApp(): boolean {
  try {
    return nativeModule?.lidarApp?.() ?? false;
  } catch {
    return false;
  }
}

/** True in the "RM LiDAR Wide" app: the 0.5x camera finds potholes while the LiDAR measures the middle of the view. */
export function isLidarWideApp(): boolean {
  try {
    return nativeModule?.lidarWideApp?.() ?? false;
  } catch {
    return false;
  }
}

export function getAvailableLenses(): string[] {
  try {
    return nativeModule?.availableLenses() ?? [];
  } catch {
    return [];
  }
}

export function getModelInfo() {
  try {
    return nativeModule?.modelInfo() ?? null;
  } catch {
    return null;
  }
}

/** Saved rides, newest first. Empty in builds without the native module. */
export async function listRides(): Promise<RideSummary[]> {
  return nativeModule ? nativeModule.listRides() : [];
}

export async function readRide(folder: string): Promise<RideDetail | null> {
  return nativeModule ? nativeModule.readRide(folder) : null;
}

export async function deleteRide(folder: string): Promise<void> {
  if (nativeModule) await nativeModule.deleteRide(folder);
}

export async function loadSettings(): Promise<string | null> {
  return nativeModule ? nativeModule.loadSettings() : null;
}

/** Saves an export file in the ride's folder; resolves with its path (null in builds without it). */
export async function writeExport(folder: string, name: string, text: string): Promise<string | null> {
  return nativeModule?.writeExport ? nativeModule.writeExport(folder, name, text) : null;
}

export async function saveSettings(json: string): Promise<void> {
  if (nativeModule) await nativeModule.saveSettings(json);
}

/** Null in builds without the native module. */
export async function readTilt(seconds: number): Promise<TiltReading | null> {
  return nativeModule ? nativeModule.readTilt(seconds) : null;
}

/** Makes (again) a ride's video with the boxes drawn in, and adds it to Photos. Keep the app on screen meanwhile. */
export async function makeBoxedVideo(folder: string): Promise<BoxedVideoResult | null> {
  return nativeModule ? nativeModule.makeBoxedVideo(folder) : null;
}

/** Progress (0-1) of makeBoxedVideo. */
export function addBoxedVideoProgressListener(listener: (e: { folder: string; progress: number }) => void) {
  return nativeModule?.addListener('onBoxedVideoProgress', listener) ?? { remove() {} };
}

/** Measures the depth of every pothole of a saved ride from its video (about a second or two per pothole). */
export async function measureDepths(folder: string): Promise<{ measured: number; potholes: number } | null> {
  return nativeModule?.measureDepths ? nativeModule.measureDepths(folder) : null;
}

/** Progress (0-1) of measureDepths. */
export function addDepthProgressListener(listener: (e: { folder: string; progress: number }) => void) {
  return nativeModule?.addListener('onDepthProgress', listener) ?? { remove() {} };
}

// ---------------- LiDAR depth test ----------------

/** One hole found in the LiDAR map (sizes measured on the road plane; depth below it). */
export type LidarHole = {
  lengthCm: number;
  widthCm: number;
  areaCm2: number;
  /** 95th percentile of the 2 cm cells' depths. */
  maxDepthCm: number;
  meanDepthCm: number;
  volumeL: number;
  /** Mean spread of the samples inside its cells: how noisy the depth is there. */
  noiseCm: number;
  samplesPerCell: number;
  cells: number;
  /** Horizontal distance from the phone now. */
  distanceM: number;
};

export type LidarStatus = {
  supported: boolean;
  /** ARKit tracking: "normal", or why it is limited. Depth is only added while it is "normal". */
  tracking: string;
  speedMs: number;
  /** Depth frames added per second. */
  fps: number;
  /** Road points used from the last frame. */
  points: number;
  /** 2 cm map cells measured so far. */
  cells: number;
  framesUsed: number;
  framesRejected: number;
  planeOk: boolean;
  /** Largest first, at most 5. */
  holes: LidarHole[];
  error?: string;
};

/** Camera height above the road from the LiDAR, parked with the phone in its mount. Not checked against a tape yet. */
export type LidarHeight =
  | {
      ok: true;
      heightCm: number;
      /** 80% of the depth pictures gave a height between these. */
      lowCm: number;
      highCm: number;
      slopeDeg: number;
      nearM: number;
      farM: number;
      pictures: number;
      tiltDownDeg: number;
      leanDeg: number;
      holding: string;
    }
  | { ok: false; error: string };

export type LidarScanViewProps = ViewProps & {
  /** Only `cameraHeight` is wanted: no road map, no points drawn. */
  heightOnly?: boolean;
  active?: boolean;
  /** ARKit's smoothed depth (less noise, but blends frames over time). Default false. */
  smoothed?: boolean;
  /** A hole needs cells at least this deep (default 1.5 cm). */
  holeDepthCm?: number;
  /** Depth farther than this is ignored (default 3 m). */
  maxRangeM?: number;
  onStatus?: (event: NativeSyntheticEvent<LidarStatus>) => void;
};

export type LidarScanHandle = {
  /** Missing in builds before 29 Dec 2026. */
  cameraHeight?(seconds: number): Promise<LidarHeight>;
  reset(): Promise<void>;
  /** Saves the map and holes to Documents/LidarTests/<date>/scan.json; resolves with the file path. */
  save(note?: string): Promise<string>;
};

const lidarModule = requireOptionalNativeModule<{ isSupported(): boolean }>('LidarScan');

export const LidarScanView: ComponentType<LidarScanViewProps & { ref?: Ref<LidarScanHandle> }> | null = lidarModule
  ? requireNativeView('LidarScan')
  : null;

/** True on phones with a LiDAR scanner. False in builds without the module. */
export function isLidarSupported(): boolean {
  try {
    return lidarModule?.isSupported() ?? false;
  } catch {
    return false;
  }
}
