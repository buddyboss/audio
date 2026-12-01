import type {HybridObject} from "react-native-nitro-modules";

/**
 * The events, named as react-native-track-player's Event: a state change,
 * the end of the queue, a failure, a new active track (the next one
 * started, or a skip), a queue change (set, add, remove, move, stop), or a
 * stop from a remote control (notification, lock screen, headset, car).
 */
export type PlaybackEventType =
	| "playback-state"
	| "playback-queue-ended"
	| "playback-error"
	| "playback-active-track-changed"
	| "playback-queue-changed"
	| "remote-stop";

export interface PlaybackEvent {
	type: PlaybackEventType;
	// Whether playback is wanted (play pressed), even while buffering
	playWhenReady: boolean;
	isBuffering: boolean;
	// The error, for "playback-error"
	message?: string;
	// How many playback commands the player had applied when this was sent
	// (load, setQueue, play, pause, stop, seekTo, skip, skipToNext,
	// skipToPrevious; each call counts once, also one that changes nothing):
	// an event sent before JS's latest command arrives late and must not undo
	// it. Queue edits, repeat mode, rate and volume are not counted.
	commandsApplied: number;
}

/**
 * A track (react-native-track-player's Track fields); its metadata fills the
 * notification / lock screen.
 */
export interface Track {
	// The audio block's key; read back by `source` to pick playback up again
	id: string;
	url: string;
	title: string;
	artist: string;
	// Notification / lock-screen image. iOS shows the app icon without one
	// (or when it fails to load); Android's media card is plain then, as it
	// draws artwork full-bleed, where an icon looks wrong
	artwork?: string;
	loop: boolean;
}

export interface PlayerOptions {
	/**
	 * Background playback (the Play Music setting): keep playing with the app
	 * in the background and after it is swiped away, with notification and
	 * lock-screen controls. Off: an in-app player only, no service.
	 *
	 * Leave it out to follow the build: on when the app declares background
	 * audio (iOS: "audio" in UIBackgroundModes; Android: the
	 * FOREGROUND_SERVICE_MEDIA_PLAYBACK permission). `false` turns it off;
	 * `true` has no effect on a build without background audio.
	 */
	backgroundPlayback?: boolean;
}

/**
 * One process-wide audio player. Every instance controls the same player, so
 * a new JS instance (the app reopened while audio kept playing) sees what is
 * playing. Times are in seconds.
 */
export interface AudioPlayer extends HybridObject<{
	ios: "swift";
	android: "kotlin";
}> {
	/** Sets the player up; call it once, before playing (`setupPlayer({})`). */
	setupPlayer(options: PlayerOptions): void;
	/** Replaces the queue with this one track. */
	load(track: Track, startPosition: number, playWhenReady: boolean): void;
	/**
	 * Plays `tracks` in order from `startIndex`; each track plays on into
	 * the next. A track with `loop` repeats itself.
	 */
	setQueue(
		tracks: Track[],
		startIndex: number,
		startPosition: number,
		playWhenReady: boolean,
	): void;
	skipToNext(): void;
	/** The previous track, or the start of this one after its first seconds. */
	skipToPrevious(): void;
	/** Makes queue[index] current, starting at `initialPosition` seconds. */
	skip(index: number, initialPosition: number): void;
	/**
	 * Inserts `tracks` before `insertBeforeIndex` (-1: at the end), without
	 * interrupting the current track.
	 */
	add(tracks: Track[], insertBeforeIndex: number): void;
	/** Removes the tracks at `indexes` (the current one moves on). */
	remove(indexes: number[]): void;
	move(fromIndex: number, toIndex: number): void;
	/**
	 * 0: off (also for tracks with `loop`), 1: repeat the current track,
	 * 2: repeat the queue. Until it is called, each track's `loop` decides.
	 */
	setRepeatMode(mode: number): void;
	play(): void;
	pause(): void;
	/** Stops and unloads the track (and the background service). */
	stop(): void;
	seekTo(seconds: number): void;
	setRate(rate: number): void;
	setVolume(volume: number): void;

	readonly position: number;
	readonly duration: number;
	readonly buffered: number;
	/** Playback is wanted (play pressed), also while buffering. */
	readonly playWhenReady: boolean;
	/** The current track, if any. */
	readonly activeTrack?: Track;
	/** The current track's index in the queue. */
	readonly activeTrackIndex: number;
	/** The queue (one track for load). */
	readonly queue: Track[];

	addEventListener(listener: (event: PlaybackEvent) => void): number;
	removeEventListener(id: number): void;
}
