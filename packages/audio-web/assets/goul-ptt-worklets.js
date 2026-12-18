/**
 * Les deux bouts de la chaîne audio, sur le fil du temps réel.
 *
 * An AudioWorklet runs on the audio rendering thread, which is the only clock
 * that matters here: `process()` is called every 128 samples whatever the main
 * thread is doing. Both the encoder and the play-out buffer live on this side
 * for that reason — a jitter buffer pulled from `setInterval` would drift
 * exactly when the page is busy, which is when it matters most.
 *
 * The WebAssembly module arrives as **bytes**, and is compiled here.
 *
 * Not as a compiled `WebAssembly.Module`, which would save the compile: a
 * Module is serializable only within one agent cluster, and a worklet is its
 * own. Posting one across is dropped silently — no exception on the sending
 * side, no `messageerror`, just a message that never arrives. Sending the
 * bytes costs a few milliseconds of compile per worklet and cannot fail that
 * way.
 *
 * `fetch` does not exist in an AudioWorkletGlobalScope, which is why the bytes
 * come from the page rather than being loaded here.
 *
 * A note on arithmetic that shapes everything below: a render quantum is 128
 * samples and an Opus frame is 960. They do not divide, so both processors
 * bridge the mismatch with a small reservoir rather than pretending the two
 * clocks line up.
 *
 * Used for a call as for a push-to-talk channel: a *transmission* is one call
 * in the first case, one press of the button in the second.
 *
 * ── The AudioContext must run at 48 kHz ──────────────────────────────────────
 *
 *     new AudioContext({ sampleRate: 48000 })
 *
 * The codec is 48 kHz and nothing here resamples. A context left at its
 * default (often 44.1 kHz on Windows) would send a voice pitched up and
 * drifting; both processors refuse to start instead, with an `error` message.
 *
 * ── Messages ─────────────────────────────────────────────────────────────────
 *
 * Both processors, page → worklet:
 *   { type: "init", bytes }        the module's bytes (an ArrayBuffer)
 * and worklet → page:
 *   { type: "ready" }              the module is compiled, the rest may follow
 *   { type: "error", code }        a negative code from the core (see abi.zig)
 *   { type: "error", message }     the module failed to load, or a wrong rate
 *
 * goul-capture, page → worklet:
 *   { type: "start", streamId, bitrate }   opens a transmission
 *   { type: "stop" }                       closes it
 * worklet → page:
 *   { type: "frame", frame }               one wire frame (Uint8Array), every 20 ms
 *
 * goul-playback, page → worklet:
 *   { type: "open", targetMs, maxMs }      opens the play-out buffer: one stream at a time
 *   { type: "open", targetMs, maxMs, voices }
 *                                          or up to `voices` (1–16) heard together, mixed
 *   { type: "frame", frame }               a frame off the socket (Uint8Array)
 *   { type: "end" }                        the transmission is over; the rest plays out
 *   { type: "end", streamId }              with voices: that one stream is over
 *                                          (without streamId: all of them)
 *   { type: "stats" }                      asks for the counters
 *   { type: "close" }                      closes the play-out buffer
 * worklet → page:
 *   { type: "stats", values }              received, played, droppedLate,
 *                                          droppedFull, underruns, concealed
 *   { type: "speakers", ids }              with voices: the stream ids heard,
 *                                          sent each time the set changes
 */

const FRAME_SAMPLES = 960;
const SAMPLE_RATE = 48000;

/**
 * Compiles the module for a processor, or says why it will not. `sampleRate`
 * is the AudioWorkletGlobalScope's own: the rate of the context it runs in.
 */
function instantiateFor(processor, bytes) {
  if (sampleRate !== SAMPLE_RATE) {
    processor.port.postMessage({
      type: "error",
      message: `AudioContext à ${sampleRate} Hz : il doit tourner à ${SAMPLE_RATE} Hz (new AudioContext({ sampleRate: ${SAMPLE_RATE} })).`,
    });
    return;
  }

  WebAssembly.instantiate(bytes, {}).then(
    ({ instance }) => {
      instance.exports._initialize();
      processor.wasm = instance.exports;
      processor.port.postMessage({ type: "ready" });
    },
    (error) => processor.port.postMessage({ type: "error", message: String(error) })
  );
}

/** Int16 full scale. Kept explicit — the asymmetry of two's complement is why
 *  clamping uses 32767 on the way up and 32768 on the way down. */
const INT16_MAX = 32767;
const INT16_MIN = -32768;

function floatToInt16(sample) {
  const scaled = sample * 32768;
  return scaled > INT16_MAX ? INT16_MAX : scaled < INT16_MIN ? INT16_MIN : scaled | 0;
}

/**
 * Capture : microphone → trames prêtes à envoyer.
 *
 * Encoding happens here rather than on the main thread so that what crosses
 * the thread boundary is a ~57-byte frame instead of 1920 bytes of raw PCM,
 * fifty times a second.
 */
class GoulCaptureProcessor extends AudioWorkletProcessor {
  constructor() {
    super();

    this.wasm = null;
    this.sending = false;

    // One frame's worth of microphone, filled 128 samples at a time.
    this.pending = new Int16Array(FRAME_SAMPLES);
    this.pendingCount = 0;

    this.port.onmessage = ({ data }) => this.handle(data);
  }

  handle(message) {
    if (message.type === "init") {
      this.instantiate(message.bytes);
      return;
    }

    if (!this.wasm) return;

    if (message.type === "start") {
      // A fresh stream must not inherit half a frame from the previous press.
      this.pendingCount = 0;
      const code = this.wasm.goul_send_open(message.streamId >>> 0, message.bitrate);
      this.sending = code === 0;
      if (!this.sending) this.port.postMessage({ type: "error", code });
      return;
    }

    if (message.type === "stop") {
      this.sending = false;
      this.wasm.goul_send_close();
    }
  }

  /** Compilation is asynchronous; `ready` is what says the module is usable. */
  instantiate(bytes) {
    instantiateFor(this, bytes);
  }

  process(inputs) {
    const channel = inputs[0]?.[0];

    // No input yet, or nothing to do: keep the node alive either way. Returning
    // false would end this processor for good, and the button can be pressed
    // again.
    if (!this.sending || !channel) return true;

    for (let i = 0; i < channel.length; i++) {
      this.pending[this.pendingCount++] = floatToInt16(channel[i]);

      if (this.pendingCount === FRAME_SAMPLES) {
        this.pendingCount = 0;
        this.emitFrame();
      }
    }

    return true;
  }

  emitFrame() {
    const w = this.wasm;
    const pcmPtr = w.goul_pcm_buffer();
    const framePtr = w.goul_frame_buffer();

    new Int16Array(w.memory.buffer, pcmPtr, FRAME_SAMPLES).set(this.pending);

    const written = w.goul_send_push(
      pcmPtr,
      FRAME_SAMPLES,
      framePtr,
      w.goul_frame_buffer_cap()
    );
    if (written <= 0) {
      this.port.postMessage({ type: "error", code: written });
      return;
    }

    // Copied, because the module reuses this buffer for the next frame and
    // postMessage is asynchronous.
    const frame = new Uint8Array(written);
    frame.set(new Uint8Array(w.memory.buffer, framePtr, written));

    this.port.postMessage({ type: "frame", frame }, [frame.buffer]);
  }
}

/**
 * Lecture : trames reçues → haut-parleur.
 *
 * The play-out buffer lives inside the WebAssembly module; this processor only
 * turns its 960-sample answers into 128-sample render quanta.
 */
class GoulPlaybackProcessor extends AudioWorkletProcessor {
  constructor() {
    super();

    this.wasm = null;
    this.open = false;
    // Several voices mixed, rather than one stream at a time.
    this.mixing = false;
    // The last set of stream ids reported, as "id,id".
    this.heard = "";

    // Decoded audio waiting to be handed out 128 samples at a time.
    this.reservoir = new Int16Array(FRAME_SAMPLES);
    this.reservoirLength = 0;
    this.reservoirRead = 0;

    this.port.onmessage = ({ data }) => this.handle(data);
  }

  handle(message) {
    if (message.type === "init") {
      this.instantiate(message.bytes);
      return;
    }

    if (!this.wasm) return;

    switch (message.type) {
      case "open": {
        // `voices` absent : un seul flux à la fois (talkie, appel à deux).
        // Présent : jusqu'à `voices` flux entendus ensemble, mélangés.
        this.mixing = Boolean(message.voices);
        this.heard = "";
        const code = this.mixing
          ? this.wasm.goul_mix_open(message.voices, message.targetMs, message.maxMs)
          : this.wasm.goul_recv_open(message.targetMs, message.maxMs);
        this.open = code === 0;
        if (!this.open) this.port.postMessage({ type: "error", code });
        break;
      }

      case "frame": {
        if (!this.open) break;
        const w = this.wasm;
        const ptr = w.goul_frame_buffer();
        const frame = message.frame;
        new Uint8Array(w.memory.buffer, ptr, w.goul_frame_buffer_cap()).set(frame);
        if (this.mixing) w.goul_mix_push(ptr, frame.length);
        else w.goul_recv_push(ptr, frame.length);
        break;
      }

      case "end":
        if (!this.mixing) this.wasm.goul_recv_end_stream();
        else if (message.streamId === undefined) this.wasm.goul_mix_end_all();
        else this.wasm.goul_mix_end_stream(message.streamId >>> 0);
        break;

      case "stats": {
        const ptr = this.wasm.goul_stats_buffer();
        const count = this.mixing ? this.wasm.goul_mix_stats(ptr, 6) : this.wasm.goul_recv_stats(ptr, 6);
        if (count === 6) {
          const values = new Uint32Array(this.wasm.memory.buffer, ptr, 6);
          this.port.postMessage({ type: "stats", values: Array.from(values) });
        }
        break;
      }

      case "close":
        this.open = false;
        // Le reste de la dernière trame ne doit pas rejouer à la réouverture.
        this.reservoirLength = 0;
        this.reservoirRead = 0;
        if (this.mixing) this.wasm.goul_mix_close();
        else this.wasm.goul_recv_close();
        break;
    }
  }

  instantiate(bytes) {
    instantiateFor(this, bytes);
  }

  process(_inputs, outputs) {
    const out = outputs[0]?.[0];
    if (!out) return true;

    for (let i = 0; i < out.length; i++) {
      if (this.reservoirRead >= this.reservoirLength && !this.refill()) {
        // Silence for the rest of this quantum: the buffer is filling, or the
        // transmission is over.
        out.fill(0, i);
        return true;
      }

      out[i] = this.reservoir[this.reservoirRead++] / 32768;
    }

    return true;
  }

  /** Asks the play-out buffer for the next 20 ms. False means silence. */
  refill() {
    if (!this.open) return false;

    const w = this.wasm;
    const ptr = w.goul_pcm_buffer();
    const samples = this.mixing ? w.goul_mix_pull(ptr, FRAME_SAMPLES) : w.goul_recv_pull(ptr, FRAME_SAMPLES);
    if (this.mixing) this.reportSpeakers(samples > 0);
    if (samples <= 0) return false;

    this.reservoir.set(new Int16Array(w.memory.buffer, ptr, samples));
    this.reservoirLength = samples;
    this.reservoirRead = 0;
    return true;
  }
}

/**
 * Who is heard, sent to the page only when it changes — a "who is speaking"
 * display without polling, and without a message every 20 ms.
 */
GoulPlaybackProcessor.prototype.reportSpeakers = function (heardSomething) {
  const w = this.wasm;
  let ids = [];
  if (heardSomething) {
    const ptr = w.goul_stats_buffer();
    const count = w.goul_mix_speakers(ptr, 16);
    if (count > 0) ids = Array.from(new Uint32Array(w.memory.buffer, ptr, count)).sort((a, b) => a - b);
  }
  const key = ids.join(",");
  if (key === this.heard) return;
  this.heard = key;
  this.port.postMessage({ type: "speakers", ids });
};

registerProcessor("goul-capture", GoulCaptureProcessor);
registerProcessor("goul-playback", GoulPlaybackProcessor);
