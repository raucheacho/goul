# Goul

The voice technology shared by Goul, Livro and Phono: built once here, and
consumed by all three as versioned packages.

It carries **voice for calls and for push-to-talk**. Phono places calls on it;
Goul and Livro run push-to-talk channels on it. Both use the same audio core,
the same wire format and the same rules, so a phone and a browser can never
disagree on how a stream decodes.

This repository currently holds:

- the **audio core**: the wire framing, the Opus codec and the jitter buffer,
  written once (in Zig) and compiled for the browser, Android and iOS. It
  knows nothing of buttons or calls: it carries *transmissions*, one call or
  one press of the button;
- the **native engine** for Expo apps: low level, with no product logic
  (capture, one voice or several mixed, output routing, interruption events),
  usable from JavaScript and from an app's own native code;
- the **talkie** for Expo apps (Goul, Livro), a push-to-talk walkie-talkie on
  top of the engine.

Each app adds its own product on top: Phono its calls (CallKit, Telecom,
earpiece, screen off against the cheek), Goul and Livro their channels. A live
audio room is several voices mixed, which the core allows and the app
orchestrates.

The realtime transport is [Konet](https://github.com/raucheacho/konet).

```
core/                   the core: sources, tests, builds for all three targets
packages/audio-web/     @raucheacho/goul-audio-web: the .wasm, the AudioWorklets, the JS API (calls and push-to-talk)
packages/audio-native/  @raucheacho/goul-audio-native: the low-level engine for Expo (Kotlin, Swift)
packages/talkie/        @raucheacho/goul-talkie: the push-to-talk walkie-talkie, on the engine
dist/                   (built) libgoul-audio.so, GoulAudioCore.xcframework
```

## Install

| Platform | Get it from |
|---|---|
| Browser (calls and push-to-talk) | `npm install @raucheacho/goul-audio-web` |
| Expo app (engine + core) | `npm install @raucheacho/goul-audio-native` (Phono) |
| Expo app (push-to-talk) | `npm install @raucheacho/goul-talkie @raucheacho/goul-audio-native` (Goul, Livro) |
| Android (core only, e.g. a call engine) | `goul-audio-android-vX.Y.Z.zip` on the [releases page](https://github.com/raucheacho/goul/releases) (`arm64-v8a`) |
| iOS (core only, e.g. a call engine) | `goul-audio-ios-vX.Y.Z.zip` on the [releases page](https://github.com/raucheacho/goul/releases) (device + simulator XCFramework) |

Every release lists the SHA-256 of its binaries in `SHA256SUMS`.

## Test

    make -C core test     # 74 core tests, then 11 on the browser module
    cd packages/audio-web && npm test   # 6 on the package and its worklets

This includes a compatibility check: `core/js/compat.test.mjs` asserts that
the core built here emits the same bytes and plays the same sound as the
binary shipped by all three apps before this repository existed.

## Build

    make -C core wasm      # -> packages/audio-web/assets/goul-audio.wasm
    make -C core android   # -> dist/android/arm64-v8a/libgoul-audio.so   (Android NDK 28.2, not 30)
    make -C core ios       # -> dist/ios/GoulAudioCore.xcframework        (macOS, Xcode)

Requires Zig 0.17.1. Nothing built is committed.

## Release

Pushing a `vX.Y.Z` tag runs `.github/workflows/release.yml`: the web, native
and talkie packages are published to npm, all at that version (the native one with the binaries of the
same version inside), and the Android and iOS binaries are attached to the
GitHub release with their checksums. Release notes come from
`.github/RELEASE_NOTES.md`. Required secret: `NPM_TOKEN`.

## Rule

A fix to the core or to the engine is made here, never inside an app, and no
app keeps a copy of either. A fix to the core reaches calls and push-to-talk alike.

## Documentation

How it works and how to change it, in French: [`docs/`](docs/README.md).

## License

MIT
