## Goul audio 2.0.0

goul is now a **low-level audio engine with no product logic**. Each app uses
it as it is and adds its own product: Phono its calls, Goul and Livro their
push-to-talk channels. No app keeps a copy of the engine any more.

### Several voices at once

Group calls and live audio rooms: the core mixes 1 to 16 voices, routed by
stream id, and says who is being heard (`goul_mix_*` in the C ABI, `openMix`
and the `voices` option of the playback worklet on the web, `voices` and
`speakers()` in the native engine). The existing ABI is unchanged.

### `@raucheacho/goul-audio-native` 2.0.0 (breaking)

- One engine per app, usable from JavaScript and from the app's native code
  (a CallKit or Telecom call engine), with `reserved` while native code holds it.
- Output routing (`speaker`, `earpiece`, `loudspeaker`) and an `onRoute` event.
- Pause on interruption, release-when-idle, Bluetooth call channel, output
  readiness and a beep, as raw capabilities.
- iOS: app-managed audio session (CallKit), microphone through
  `AVAudioSinkNode` (no more 100 ms bursts), recovery from engine
  configuration changes.

- Android: a connected headset always takes precedence, `loudspeaker`
  included; recording without an output uses the phone's raw microphone, with
  software gain on devices that have no automatic gain control.

Apps of 1.x that used the push-to-talk API move to `@raucheacho/goul-talkie`.

### `@raucheacho/goul-talkie` 2.0.0 (new)

The push-to-talk walkie-talkie, with exactly the API of
`goul-audio-native` 1.x: change the package name, nothing else.

### Fixes

- The end of a transmission always plays out, even below the start target.
- A gap of N frames is filled by N frames in place, the last one rebuilt from
  the next packet's FEC.
- iOS: no more chopped voice with a 1024 or 512-sample I/O buffer.
- Android: stream ids above 2³¹ − 1 are no longer capped.
- Web: the worklets refuse an `AudioContext` that is not at 48 kHz.

### Install

- **Expo app**: `npm install @raucheacho/goul-audio-native` (and
  `@raucheacho/goul-talkie` for push-to-talk)
- **Browser**: `npm install @raucheacho/goul-audio-web`
- **Android**: `goul-audio-android-*.zip` below (`arm64-v8a`)
- **iOS**: `goul-audio-ios-*.zip` below (device + simulator XCFramework)

Checksums are in `SHA256SUMS`.
