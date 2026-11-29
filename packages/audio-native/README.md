# @raucheacho/goul-audio-native

The push-to-talk audio engine for Expo apps (Android, iOS), around the Goul
core: capture, playback and routing in Kotlin and Swift, with the Opus codec,
framing and jitter buffer of the core built by this repository for the same
version. Used by Goul and Livro.

Audio never crosses into JavaScript as samples: only as encoded frames, on
their way to the socket and back.

## Install

```bash
npm install @raucheacho/goul-audio-native
npx expo prebuild
```

An Expo module: it autolinks, and needs a development build (not Expo Go).
Android ships `arm64-v8a` only. The app declares `BLUETOOTH_CONNECT` (Android
12+) to route voice to a Bluetooth headset; `RECORD_AUDIO` and
`MODIFY_AUDIO_SETTINGS` come with the module.

## Use

```ts
import * as GoulAudio from "@raucheacho/goul-audio-native";

const paused = await GoulAudio.startListening(120, 400); // target and max buffer, ms (the defaults)
GoulAudio.onFrame((frame) => socket.send(frame));        // while transmitting
GoulAudio.receive(frame);                                 // each frame from the socket
GoulAudio.onAudioState((paused) => …);                    // another app's call
await GoulAudio.startTransmitting(streamId, bitrate);
```

| Function | Purpose |
|---|---|
| `startListening(targetMs, maxMs)` | Opens playback. Resolves `true` if it starts paused because a call holds the audio |
| `receive(frame)`, `endStream()` | Feeds the play-out buffer; ends the current talker's stream |
| `startTransmitting(streamId, bitrate)`, `stopTransmitting()` | Microphone on and off (24 kb/s by default). Rejects with `ERR_AUDIO_BUSY` during a call, which `isAudioBusy(error)` recognises |
| `onFrame(listener)`, `onAudioState(listener)` | Encoded frames to send; paused or resumed by another app's call |
| `setMusicMode(on)` | Holds the call audio route only during an exchange and releases it 10 s after, so a Bluetooth headset goes back to music |
| `prepare()` | Someone took the floor: open the output before their voice arrives (music mode) |
| `requestMicrophone()`, `requestBluetoothRouting()` | Ask the permissions explicitly (the platforms do not) |
| `stats()` | `received, played, droppedLate, droppedFull, underruns, concealed` |
| `stop()` | Releases everything |

## Behaviour worth knowing

- **Routing**: Android uses `MODE_IN_COMMUNICATION` and prefers Bluetooth,
  then wired, then the loudspeaker, never the earpiece; iOS uses
  `playAndRecord` with `videoChat` and `mixWithOthers`.
- **The communication mode is always released** (`MODE_NORMAL`) on stop and
  during another app's call; restoring "the previous mode" kept it forever
  when that mode belonged to a call.
- **During a call** in another app, the engine pauses and resumes by itself.

## Local development

```bash
make -C core android ios                    # build the core
packages/audio-native/scripts/copy-binaries.sh
```

Then point an app at this folder. A release (`vX.Y.Z` tag) copies the
binaries of that version into the package and publishes it.
