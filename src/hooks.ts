import {useEffect, useRef, useState} from "react";
import {getAudioPlayer} from "./player";
import {PlaybackEventType} from "./events";
import type {PlaybackEvent, Track} from "./AudioPlayer.nitro";

/**
 * Calls `handler` for each player event of the given types (all types when
 * `types` is omitted). The handler may change between renders.
 */
export const usePlaybackEvent = (
	types: PlaybackEventType[] | undefined,
	handler: (event: PlaybackEvent) => void,
) => {
	const handlerRef = useRef(handler);
	handlerRef.current = handler;
	const key = types?.join(",");

	useEffect(() => {
		const wanted = key?.split(",");
		const player = getAudioPlayer();
		const id = player.addEventListener((event) => {
			if (!wanted || wanted.includes(event.type)) {
				handlerRef.current(event);
			}
		});
		return () => player.removeEventListener(id);
	}, [key]);
};

export interface PlaybackStatus {
	// Play pressed (also while buffering)
	playWhenReady: boolean;
	isBuffering: boolean;
	// The last error message, cleared when playback restarts
	error?: string;
}

/** Play / pause, buffering and error state, updated on player events. */
export const usePlaybackState = (): PlaybackStatus => {
	const [status, setStatus] = useState<PlaybackStatus>(() => ({
		playWhenReady: getAudioPlayer().playWhenReady,
		isBuffering: false,
	}));

	usePlaybackEvent(undefined, (event) => {
		if (event.type === PlaybackEventType.PlaybackError) {
			setStatus({
				playWhenReady: event.playWhenReady,
				isBuffering: false,
				error: event.message,
			});
		} else if (event.type !== PlaybackEventType.RemoteStop) {
			setStatus((previous) =>
				previous.playWhenReady === event.playWhenReady &&
				previous.isBuffering === event.isBuffering &&
				!previous.error
					? previous
					: {
							playWhenReady: event.playWhenReady,
							isBuffering: event.isBuffering,
						},
			);
		}
	});

	return status;
};

/** Whether playback is on (play pressed), also while buffering. */
export const useIsPlaying = (): boolean => usePlaybackState().playWhenReady;

// A new current track, or a new / edited / cleared queue
const TRACK_EVENTS: PlaybackEventType[] = [
	PlaybackEventType.PlaybackActiveTrackChanged,
	PlaybackEventType.PlaybackQueueChanged,
];

/** The current track, or undefined when nothing is loaded. */
export const useActiveTrack = (): Track | undefined => {
	const [track, setTrack] = useState(() => getAudioPlayer().activeTrack);

	usePlaybackEvent(TRACK_EVENTS, () => setTrack(getAudioPlayer().activeTrack));

	return track;
};

/** The queue and the current track's index in it. */
export const useQueue = (): {queue: Track[]; activeTrackIndex: number} => {
	const read = () => {
		const player = getAudioPlayer();
		return {queue: player.queue, activeTrackIndex: player.activeTrackIndex};
	};
	const [value, setValue] = useState(read);

	usePlaybackEvent(TRACK_EVENTS, () => setValue(read()));

	return value;
};

export interface Progress {
	// Seconds
	position: number;
	duration: number;
	buffered: number;
}

/** Position, duration and buffered time, polled every `updateInterval` ms. */
export const useProgress = (updateInterval = 1000): Progress => {
	const read = (): Progress => {
		const player = getAudioPlayer();
		return {
			position: player.position,
			duration: player.duration,
			buffered: player.buffered,
		};
	};
	const [progress, setProgress] = useState(read);

	useEffect(() => {
		const timer = setInterval(() => {
			const next = read();
			setProgress((previous) =>
				previous.position === next.position &&
				previous.duration === next.duration &&
				previous.buffered === next.buffered
					? previous
					: next,
			);
		}, updateInterval);
		return () => clearInterval(timer);
	}, [updateInterval]);

	return progress;
};
