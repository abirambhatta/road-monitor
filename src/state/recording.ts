import { useSyncExternalStore } from 'react';

// Whether an inspection is recording. The root layout reads it to hide the
// tab bar and status bar so the camera gets the whole screen.
let recording = false;
const listeners = new Set<() => void>();

export function setRecording(value: boolean) {
  if (value === recording) return;
  recording = value;
  listeners.forEach((l) => l());
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function useRecording() {
  return useSyncExternalStore(subscribe, () => recording);
}
