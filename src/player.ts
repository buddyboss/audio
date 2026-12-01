import {NitroModules} from "react-native-nitro-modules";
import type {AudioPlayer} from "./AudioPlayer.nitro";

let player: AudioPlayer | undefined;

/** The shared player (one per app), created on first use. */
export const getAudioPlayer = (): AudioPlayer => {
	if (!player) {
		player = NitroModules.createHybridObject<AudioPlayer>("AudioPlayer");
	}
	return player;
};
