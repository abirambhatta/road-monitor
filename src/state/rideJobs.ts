import { activateKeepAwakeAsync, deactivateKeepAwake } from 'expo-keep-awake';
import { useSyncExternalStore } from 'react';
import { Alert } from 'react-native';

import {
  addBoxedVideoProgressListener,
  addDepthProgressListener,
  makeBoxedVideo,
  measureDepths,
} from '../../modules/road-detector';

/**
 * The slow work on a saved ride ("Make video with boxes", "Measure depths"): one at a time. Kept outside the screens,
 * so it goes on, and its progress still shows, when the ride's page is closed.
 */
export type RideJob = { folder: string; kind: 'video' | 'depths'; progress: number };

/** `done` goes up when a job ends, so screens know to read the rides again. */
type State = { job: RideJob | null; done: number };

const KEEP_AWAKE = 'ride-job';
let state: State = { job: null, done: 0 };
let listening = false;
const listeners = new Set<() => void>();

function set(next: State) {
  state = next;
  listeners.forEach((l) => l());
}

function listen() {
  if (listening) return;
  listening = true;
  const update = (kind: RideJob['kind']) => (e: { folder: string; progress: number }) => {
    const j = state.job;
    if (j && j.folder === e.folder && j.kind === kind) set({ ...state, job: { ...j, progress: e.progress } });
  };
  addBoxedVideoProgressListener(update('video'));
  addDepthProgressListener(update('depths'));
}

export function startRideJob(folder: string, kind: RideJob['kind']) {
  if (state.job) return;
  listen();
  set({ ...state, job: { folder, kind, progress: 0 } });
  // iOS stops video work when the screen locks, so keep it on meanwhile.
  activateKeepAwakeAsync(KEEP_AWAKE).catch(() => {});
  const work =
    kind === 'video'
      ? makeBoxedVideo(folder).then((r) =>
          Alert.alert(
            'Video with boxes made',
            r?.savedToPhotos ? 'Saved to Photos and in Files › Road Monitor.' : 'Saved in Files › Road Monitor.',
          ),
        )
      : measureDepths(folder).then((r) => {
          if (r) Alert.alert('Depths measured', `${r.measured} of ${r.potholes} potholes gave a depth.`);
        });
  work
    .catch((e: Error) => Alert.alert(kind === 'video' ? 'Video not made' : 'Depths not measured', e.message))
    .finally(() => {
      set({ job: null, done: state.done + 1 });
      deactivateKeepAwake(KEEP_AWAKE).catch(() => {});
    });
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function useRideJobs(): State {
  return useSyncExternalStore(subscribe, () => state);
}

/** "Measuring depths… 40%" */
export function jobLabel(j: RideJob): string {
  return `${j.kind === 'depths' ? 'Measuring depths' : 'Making the video'}… ${Math.round(j.progress * 100)}%`;
}
