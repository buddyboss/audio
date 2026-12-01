import type {PlaybackEventType as NativeEventType} from "./AudioPlayer.nitro";

/** The player's event types, for `event.type`. */
export const PlaybackEventType = {
	// Play / pause or buffering changed
	PlaybackState: "playback-state",
	// The last track ended
	PlaybackQueueEnded: "playback-queue-ended",
	// Playback failed; see `event.message`
	PlaybackError: "playback-error",
	// The next track started, or a skip
	PlaybackActiveTrackChanged: "playback-active-track-changed",
	// The queue was set, edited (add, remove, move) or cleared (stop)
	PlaybackQueueChanged: "playback-queue-changed",
	// Stop pressed on the notification, lock screen, headset or car
	RemoteStop: "remote-stop",
} as const satisfies Record<string, NativeEventType>;

export type PlaybackEventType = NativeEventType;
