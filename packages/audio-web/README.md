# @raucheacho/goul-audio-web

Goul's audio core for the browser: the same code the phones run (Opus codec,
wire framing, jitter buffer), compiled to WebAssembly. It carries voice for
**calls and push-to-talk** alike: a *transmission* is one call, or one press
of the button, each with its own stream id.

```sh
npm install @raucheacho/goul-audio-web
```

## What's in the package

| | |
|---|---|
| `assets/goul-audio.wasm` | the audio core; imports nothing from the host |
| `assets/goul-ptt-worklets.js` | the `goul-capture` and `goul-playback` AudioWorklets that run it on the audio thread |
| `GoulAudio` (import) | the same core, callable from JavaScript (tests, tools, Node.js) |

Both files in `assets/` must be **served with your page**: an AudioWorklet is
loaded from a URL, not imported.

The `AudioContext` **must run at 48 kHz** — the codec's rate; nothing
resamples. Left at its default (often 44.1 kHz on Windows), the worklets
refuse to start and answer `{ type: "error", message }`.

```js
// In the page: a 48 kHz context, the worklets, then each one gets the module's bytes.
const context = new AudioContext({ sampleRate: 48000 });
// It answers { type: "ready" }, or { type: "error", message }.
await context.audioWorklet.addModule("/goul-ptt-worklets.js");
const bytes = await (await fetch("/goul-audio.wasm")).arrayBuffer();

const capture = new AudioWorkletNode(context, "goul-capture", { numberOfInputs: 1, numberOfOutputs: 0, channelCount: 1 });
capture.port.postMessage({ type: "init", bytes: bytes.slice(0) });
capture.port.postMessage({ type: "start", streamId, bitrate: 24_000 }); // → { type: "frame", frame }
```

The full message protocol of both worklets is documented at the top of
`assets/goul-ptt-worklets.js`.

```js
// Off the audio thread.
import { GoulAudio } from "@raucheacho/goul-audio-web";

const audio = await GoulAudio.instantiate(bytes);
audio.openSender(streamId);
const frame = audio.encode(pcm); // Int16Array of 960 samples → one wire frame
```

## Several voices at once

By default the play-out takes one transmission at a time, a new one replacing
the last: a call between two, a push-to-talk channel. Opened with `voices`
(1 to 16), it hears that many at once and mixes them, routed by stream id: a
group call, a live audio room.

```js
playback.port.postMessage({ type: "open", targetMs: 120, maxMs: 400, voices: 8 });
playback.port.postMessage({ type: "end", streamId });   // that talker is done (no id: all)
// → { type: "speakers", ids } whenever the set of voices heard changes
```

Off the audio thread: `openMix`, `pushMix`, `pullMix`, `endMixStream`,
`speakers`, `mixStats`, `closeMix` (`MAX_VOICES` is 16).

## Format

48 kHz mono, 20 ms frames (960 samples). Each frame on the wire is a 4-byte
stream id and a 2-byte sequence number (little-endian), followed by one Opus
packet. When the network runs late, the jitter buffer **drops** audio rather
than playing it back faster. A frame dropped by the server is rebuilt in place
(from the next packet's FEC, or by concealment), and the end of a transmission
always plays out once `end` is sent.

## Development

    make -C ../../core wasm   # builds assets/goul-audio.wasm
    npm run build && npm test

## License

MIT
