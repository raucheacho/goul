# @raucheacho/goul-talkie

A push-to-talk walkie-talkie for Expo apps, on top of
[`@raucheacho/goul-audio-native`](../audio-native). Used by Goul and Livro.

The engine has no product logic; this package makes it a talkie:

- loudspeaker by default, never the earpiece (a headset comes first);
- one transmission at a time, a new one replacing the last;
- pause during another app's call (phone, WhatsApp), resumed by itself;
- "music mode" for Bluetooth headsets: the call channel is held only during an
  exchange (Android), or not taken at all (iOS);
- a beep when the floor is yours and the headset had to switch (Android).

## Install

```bash
npm install @raucheacho/goul-talkie @raucheacho/goul-audio-native
npx expo prebuild
```

## Use

```ts
import * as Talkie from "@raucheacho/goul-talkie";

Talkie.setMusicMode(false);
const paused = await Talkie.startListening(120, 400);
Talkie.onFrame((frame) => socket.send(frame));
Talkie.receive(frame);
Talkie.onAudioState((paused) => …);
await Talkie.startTransmitting(streamId);
```

The API is the one `goul-audio-native` 1.x had: an app moving from it changes
the package name and nothing else. `frameSamples`, `sampleRate`,
`startListening`, `onAudioState`, `isAudioBusy`, `setMusicMode`, `prepare`,
`receive`, `endStream`, `startTransmitting`, `stopTransmitting`, `onFrame`,
`stats`, `stop`, `requestMicrophone`, `requestBluetoothRouting`.
