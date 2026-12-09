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
  recording: boolean;
  /** Video stabilisation really in use: off, standard, cinematic, cinematicExtended, cinematicExtendedEnhanced. */
  stabilization?: string;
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
  onStatus?: (event: NativeSyntheticEvent<DetectorStatus>) => void;
  onExportProgress?: (event: NativeSyntheticEvent<{ progress: number }>) => void;
  onRecordingFinished?: (event: NativeSyntheticEvent<RecordingFinished>) => void;
};

export type RoadDetectorHandle = {
  /** Starts recording the ride; resolves with the ride folder path. The native side records GPS itself
   *  (gps.jsonl, with course and heading) and writes one record + photo per pothole (potholes.jsonl). */
  startRecording(): Promise<string>;
  /** Stops; resolves once the clean video is saved. The boxed copy follows via onRecordingFinished. */
  stopRecording(): Promise<RecordingStopped>;
};

/** A saved ride, as listed by the native module (newest first). */
export type RideSummary = {
  name: string;
  folder: string;
  started?: string;
  frameRate?: number;
  potholes: number;
  gpsFixes: number;
  /** Metres along the GPS track (fixes with accuracy <= 20 m only). */
  distanceM: number;
  durationS?: number;
  vehicleName?: string;
  /** False for rides recorded before pothole records existed (9 Dec 2026). */
  hasPotholeRecords: boolean;
};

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
  photo?: string;
  /** Full path of the photo on this phone, if the file exists. */
  photoPath?: string;
};

export type RideDetail = {
  name: string;
  folder: string;
  potholes: PotholeRecord[];
  track: { lat: number; lon: number; t?: number; accuracy?: number }[];
  meta?: Record<string, unknown>;
};

type NativeModuleShape = {
  availableLenses(): string[];
  modelInfo(): { loaded: boolean; name: string; classes: string[]; error?: string };
  listRides(): Promise<RideSummary[]>;
  readRide(folder: string): Promise<RideDetail>;
  deleteRide(folder: string): Promise<void>;
  loadSettings(): Promise<string | null>;
  saveSettings(json: string): Promise<void>;
  readTilt(seconds: number): Promise<TiltReading>;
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

export async function saveSettings(json: string): Promise<void> {
  if (nativeModule) await nativeModule.saveSettings(json);
}

/** Null in builds without the native module. */
export async function readTilt(seconds: number): Promise<TiltReading | null> {
  return nativeModule ? nativeModule.readTilt(seconds) : null;
}
