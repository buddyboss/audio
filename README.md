# audio-player

In-house audio player for BuddyBoss App audio blocks, built as a
[Nitro module](https://nitro.margelo.com): ExoPlayer / Media3 on Android,
AVPlayer on iOS. Supports React Native's New Architecture only.

## Usage

There is one player per app. Every call controls the same player, so audio
keeps playing across screens. Times are in seconds.

> In the BuddyBoss App, audio blocks drive this player through
> `AudioPlaybackHost`. Custom code should normally use the app's
> `playAudio` / `TrackPlayer` wrappers. Use the player directly only when
> nothing else in the app is playing audio.

### Set up

Call this once, before playing anything.

Background playback is set automatically from the build. When the build
config has the Play Music setting, the build declares background audio (iOS:
`audio` in `UIBackgroundModes`; Android: the
`FOREGROUND_SERVICE_MEDIA_PLAYBACK` permission). The player then keeps
playing in the background and after the app is swiped away, with
notification and lock-screen controls. Otherwise it plays only while the app
is open.

```ts
import {getAudioPlayer} from "bb-audio-player";

const player = getAudioPlayer();

player.setupPlayer({});
```

To keep audio in the app even when the build allows background playback:

```ts
player.setupPlayer({backgroundPlayback: false});
```

`backgroundPlayback: true` does nothing on a build without background audio.

### Play one track

```ts
player.load(
	{
		id: "ep-1",
		url: "https://example.com/ep1.mp3",
		title: "Episode 1",
		artist: "My Podcast",
		artwork: "https://example.com/cover.jpg", // optional; iOS shows the app icon without it
		loop: false,
	},
	0, // start position
	true, // play when ready
);
```

### Controls

```ts
player.play();
player.pause();
player.seekTo(30);
player.setRate(1.5);
player.setVolume(0.5);
player.stop(); // also stops the background service
```

### Play a playlist

```ts
const tracks = [
	{id: "ep-1", url: "https://example.com/ep1.mp3", title: "Episode 1", artist: "My Podcast", loop: false},
	{id: "ep-2", url: "https://example.com/ep2.mp3", title: "Episode 2", artist: "My Podcast", loop: false},
	{id: "ep-3", url: "https://example.com/ep3.mp3", title: "Episode 3", artist: "My Podcast", loop: false},
];

// Start at the second track, from 0 seconds, playing
player.setQueue(tracks, 1, 0, true);

player.skipToNext();
player.skipToPrevious(); // restarts the current track after its first seconds
player.skip(0, 0); // jump to tracks[0]
```

### Edit the queue

None of these interrupt the current track.

```ts
player.add([{id: "ep-4", url: "https://example.com/ep4.mp3", title: "Episode 4", artist: "My Podcast", loop: false}], -1); // -1: at the end
player.remove([0]);
player.move(1, 0);
player.setRepeatMode(2); // 0: off, 1: repeat track, 2: repeat queue (until set, each track's `loop` decides)
```

### Read the state

```ts
player.position; // seconds played
player.duration; // 0 until known
player.buffered;
player.playWhenReady; // play pressed (also while buffering)
player.activeTrack; // current track, or undefined
player.activeTrackIndex;
player.queue;
```

### Listen to events

```ts
import {PlaybackEventType} from "bb-audio-player";

const id = player.addEventListener((event) => {
	switch (event.type) {
		case PlaybackEventType.PlaybackState:
			console.log("playing:", event.playWhenReady, "buffering:", event.isBuffering);
			break;
		case PlaybackEventType.PlaybackActiveTrackChanged:
			console.log("now playing:", player.activeTrack?.title);
			break;
		case PlaybackEventType.PlaybackQueueEnded:
			console.log("finished");
			break;
		case PlaybackEventType.PlaybackQueueChanged:
			console.log("queue:", player.queue.length, "tracks");
			break;
		case PlaybackEventType.PlaybackError:
			console.log("error:", event.message);
			break;
		case PlaybackEventType.RemoteStop:
			console.log("stopped from the notification / lock screen");
			break;
	}
});

player.removeEventListener(id);
```

## Hooks

The hooks only read the player, so they are safe in any component.

### `useIsPlaying`

```tsx
import {Button} from "react-native";
import {getAudioPlayer, useIsPlaying} from "bb-audio-player";

export const PlayPauseButton = () => {
	const isPlaying = useIsPlaying();
	const player = getAudioPlayer();
	return (
		<Button
			title={isPlaying ? "Pause" : "Play"}
			onPress={() => (isPlaying ? player.pause() : player.play())}
		/>
	);
};
```

### `usePlaybackState`

```tsx
import {Text} from "react-native";
import {usePlaybackState} from "bb-audio-player";

export const Status = () => {
	const {playWhenReady, isBuffering, error} = usePlaybackState();
	if (error) return <Text>Error: {error}</Text>;
	if (isBuffering) return <Text>Loading…</Text>;
	return <Text>{playWhenReady ? "Playing" : "Paused"}</Text>;
};
```

### `useProgress`

Polls the player every second by default. Pass a shorter interval for a
smooth seek bar.

```tsx
import {Text} from "react-native";
import {useProgress} from "bb-audio-player";

export const Time = () => {
	const {position, duration} = useProgress(500);
	return (
		<Text>
			{Math.floor(position)} / {Math.floor(duration)} s
		</Text>
	);
};
```

### `useActiveTrack`

```tsx
import {Text} from "react-native";
import {useActiveTrack} from "bb-audio-player";

export const NowPlaying = () => {
	const track = useActiveTrack();
	return <Text>{track ? `${track.title} - ${track.artist}` : "Nothing playing"}</Text>;
};
```

### `useQueue`

```tsx
import {FlatList, Text, TouchableOpacity} from "react-native";
import {getAudioPlayer, useQueue} from "bb-audio-player";

export const Playlist = () => {
	const {queue, activeTrackIndex} = useQueue();
	return (
		<FlatList
			data={queue}
			keyExtractor={(track) => track.id}
			renderItem={({item, index}) => (
				<TouchableOpacity onPress={() => getAudioPlayer().skip(index, 0)}>
					<Text>
						{index === activeTrackIndex ? "▶ " : ""}
						{item.title}
					</Text>
				</TouchableOpacity>
			)}
		/>
	);
};
```

### `usePlaybackEvent`

Runs a callback on player events. Pass the event types you want, or
`undefined` for all of them.

```tsx
import {PlaybackEventType, usePlaybackEvent} from "bb-audio-player";

export const useLogFinished = () => {
	usePlaybackEvent([PlaybackEventType.PlaybackQueueEnded], () => {
		console.log("Playlist finished");
	});
};
```

### All together: a mini player

```tsx
import {Button, Text, View} from "react-native";
import {getAudioPlayer, useActiveTrack, useIsPlaying, useProgress} from "bb-audio-player";

export const MiniPlayer = () => {
	const player = getAudioPlayer();
	const track = useActiveTrack();
	const isPlaying = useIsPlaying();
	const {position, duration} = useProgress();

	if (!track) return null;

	return (
		<View>
			<Text>{track.title}</Text>
			<Text>
				{Math.floor(position)} / {Math.floor(duration)} s
			</Text>
			<Button title="-10s" onPress={() => player.seekTo(Math.max(0, position - 10))} />
			<Button title={isPlaying ? "Pause" : "Play"} onPress={() => (isPlaying ? player.pause() : player.play())} />
			<Button title="+10s" onPress={() => player.seekTo(position + 10)} />
			<Button title="Next" onPress={() => player.skipToNext()} />
			<Button title="Stop" onPress={() => player.stop()} />
		</View>
	);
};
```

## Development

The spec lives in `src/AudioPlayer.nitro.ts`. After changing it, regenerate
the bindings and commit `nitrogen/generated`:

```sh
npm install
npm run codegen
```
