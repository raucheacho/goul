# @raucheacho/goul-audio-native

Goul's low-level audio engine for Expo apps (Android, iOS): capture, playback
of one voice or several mixed, output routing and interruption events, in
Kotlin and Swift, around the Opus codec, framing and jitter buffer of the core
built by this repository for the same version.

It has no product logic. *When* to listen, talk or switch output is the app's
call: a push-to-talk channel (see [`@raucheacho/goul-talkie`](../talkie)), a
phone call with CallKit or Telecom (Phono), voice notes, a live audio room.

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

## Use from JavaScript

```ts
import * as audio from "@raucheacho/goul-audio-native";

audio.setRoute("speaker");
const paused = await audio.startListening({ targetMs: 120, maxMs: 400 });
audio.onFrame((frame) => socket.send(frame));   // while transmitting
audio.receive(frame);                            // each frame from the socket
await audio.startTransmitting(streamId);
```

| Function | Purpose |
|---|---|
| `startListening({ targetMs, maxMs, voices })` | Opens playback. Without `voices`, one stream at a time, a new one replacing the last. With `voices` (1 to 16), that many streams heard at once, mixed: a group call, a live room. Resolves `true` if it starts paused because another app's call holds the audio |
| `receive(frame)`, `endStream(streamId?)` | Feeds the play-out buffer or the mix; ends a stream, whose last frames then play out (with `voices`: that stream, or all without an id) |
| `speakers()` | With `voices`: the stream ids heard in the last frame played |
| `startTransmitting(streamId, bitrate)`, `stopTransmitting()` | Microphone on and off (24 kb/s by default). `streamId` is any 32-bit id, signed or not. Resolves `true` if the output had to open for it. Rejects with `ERR_AUDIO_BUSY` during another app's call (`isAudioBusy`) |
| `onFrame`, `onAudioState`, `onRoute` | Encoded frames to send; paused or resumed by another app's call; the output in use (`speaker`, `earpiece`, `headset`, `bluetooth`, `none`) |
| `setRoute(route)`, `output()` | `speaker` (headset, else loudspeaker, never the earpiece), `earpiece` (headset, else earpiece, as a phone call), `loudspeaker` (the call's speaker button: the loudspeaker instead of the earpiece). A connected headset always comes first |
| `setPauseOnInterruption(on)` | Pause during another app's call and resume by itself (on by default) |
| `setReleaseWhenIdle(ms)` | Android: hold the communication route only during activity, released after `ms` of silence (0, the default: the whole session) |
| `setBluetoothCallChannel(on)` | iOS, `speaker` route: take a Bluetooth headset's call channel (default) or leave it on its music channel |
| `prepare()`, `awaitOutputReady(ms)`, `playTone(ms)` | Open the output before a voice arrives; wait for a headset's call channel; a short beep on the voice channel (Android) |
| `requestMicrophone()`, `requestBluetoothRouting()` | Ask the permissions explicitly (the platforms do not) |
| `stats()` | `received, played, droppedLate, droppedFull, underruns, concealed` |
| `stop()` | Releases everything |

## Microphone

With an output open (a call, a talkie), the platform's voice-call path with its
echo cancellation and automatic gain. Without one (recording a voice note),
the phone's own microphone, since a Bluetooth headset's microphone is silent
without its call channel. On Android devices without automatic gain control,
a voice note is recorded from the raw microphone, and the engine applies its
own gain.

## Use from an app's native code

One engine per app, shared with the JavaScript module: `AudioEngine.shared(context)`
in Kotlin, `AudioEngine.shared` in Swift. A call engine that must run without
JavaScript (lock screen, CallKit, Telecom) drives it directly:

- `reserved = true` while it holds the engine: the JavaScript module then
  refuses to start (`ERR_ENGINE_RESERVED`, `isEngineReserved`) and ignores the
  rest, and other apps' calls no longer pause it;
- `startPlayback` / `startListening(…, managedSession: true)` on iOS when
  CallKit activates the session, after `prepareSession()`;
- `addRouteListener` to follow the output (to turn the screen off against the
  cheek, for instance: that is the app's business, not the engine's).

The Android gradle project is named `goul-audio`
(`implementation project(':goul-audio')`), the pod `GoulAudio`.

## Local development

```bash
make -C core android ios                    # build the core
packages/audio-native/scripts/copy-binaries.sh
```

Then point an app at this folder (`npm pack` gives the exact published
contents). A release (`vX.Y.Z` tag) copies the binaries of that version into
the package and publishes it.
