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

type NativeModuleShape = {
  availableLenses(): string[];
  modelInfo(): { loaded: boolean; name: string; classes: string[]; error?: string };
};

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
