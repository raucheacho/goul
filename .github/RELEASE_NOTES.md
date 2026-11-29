## Goul audio 1.1.0

New package **`@raucheacho/goul-audio-native`**: the push-to-talk engine for
Expo apps (Kotlin, Swift), with the core of this version inside. Goul and Livro
no longer copy it into their own source.

- The communication audio mode is always released on stop and during another
  app's call (a Bluetooth headset no longer stays stuck on its call channel).
- Pauses during another app's call and resumes by itself.
- Music mode: the call route is held only during an exchange.
- The talk beep plays as soon as the headset's call channel is ready.

The core itself is unchanged.

### Install

- **Expo app**: `npm install @raucheacho/goul-audio-native`
- **Browser**: `npm install @raucheacho/goul-audio-web`
- **Android**: `goul-audio-android-*.zip` below (`arm64-v8a`)
- **iOS**: `goul-audio-ios-*.zip` below (device + simulator XCFramework)

Checksums are in `SHA256SUMS`.
