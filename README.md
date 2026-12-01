# bb-audio-player

In-house audio player for BuddyBoss App audio blocks, built as a
[Nitro module](https://nitro.margelo.com): ExoPlayer / Media3 on Android,
AVPlayer on iOS.

## Install

```json
"bb-audio-player": "github:buddyboss/audio#semver:^1.0.0"
```

React Native autolinking picks it up from `node_modules`; on iOS run
`pod install`. Requires `react-native-nitro-modules`.

## Usage

```ts
import {getAudioPlayer} from "bb-audio-player";

const player = getAudioPlayer();
```

## Development

The spec lives in `src/AudioPlayer.nitro.ts`. After changing it, regenerate
the bindings and commit `nitrogen/generated`:

```sh
npm install
npm run codegen
```

Keep `nitrogen` and `react-native-nitro-modules` in `devDependencies` at the
app's `react-native-nitro-modules` version.

## Release

Bump `version` in `package.json`, commit, tag `vX.Y.Z` and push the tag. The
app pins a semver range on the tag.
