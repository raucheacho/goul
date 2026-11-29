import { requireNativeModule } from "expo-modules-core";
import { PermissionsAndroid, Platform } from "react-native";

/**
 * Le cœur audio de Goul, sur le téléphone.
 *
 * The same Zig source the dispatch console runs as WebAssembly: same Opus
 * settings, same frame format, same play-out buffer. A rider and a dispatcher
 * cannot disagree about how a stream decodes, because there is one
 * implementation of it.
 *
 * Frames arrive here already framed and leave the same way — this module never
 * sees a socket, and the socket never sees a sample.
 */

export interface PlayoutStats {
  received: number;
  played: number;
  /** Frames thrown away to stay live after a network stall. */
  droppedLate: number;
  droppedFull: number;
  underruns: number;
  /** Frames the decoder invented to cover a gap. */
  concealed: number;
}

interface Native {
  frameSamples(): number;
  sampleRate(): number;

  startListening(targetMs: number, maxMs: number): Promise<boolean>;
  receive(frame: Uint8Array): void;
  endStream(): void;
  setMusicMode(value: boolean): void;
  prepare(): void;

  startTransmitting(streamId: number, bitrate: number): Promise<void>;
  stopTransmitting(): Promise<void>;

  stats(): number[];
  stop(): Promise<void>;
  /** iOS only — Android goes through PermissionsAndroid. */
  requestMicrophone?(): Promise<boolean>;

  addListener(event: "onFrame", listener: (payload: { frame: Uint8Array }) => void): {
    remove(): void;
  };
  addListener(event: "onAudioState", listener: (payload: { paused: boolean }) => void): {
    remove(): void;
  };
}

const native = requireNativeModule<Native>("GoulAudio");

/** Samples in one 20 ms frame. */
export const frameSamples = () => native.frameSamples();

/** 48 kHz. */
export const sampleRate = () => native.sampleRate();

/**
 * Starts playback. No microphone permission involved — a rider must hear their
 * team whether or not they can answer.
 *
 * Rend `true` si elle démarre en pause : un appel (téléphone, WhatsApp) tient
 * l'audio. Ce n'est pas une erreur ; elle reprend seule, et `onAudioState` le dit.
 */
export const startListening = (targetMs = 120, maxMs = 400) =>
  native.startListening(targetMs, maxMs);

/**
 * La pause pendant un appel, puis la reprise. Un appel qui arrive en pleine
 * émission coupe aussi le micro : la parole est alors à rendre.
 */
export const onAudioState = (listener: (paused: boolean) => void) =>
  native.addListener("onAudioState", ({ paused }) => listener(paused));

/** Le refus d'ouvrir le micro parce qu'un appel tient l'audio. */
export const isAudioBusy = (cause: unknown) =>
  (cause as { code?: unknown } | null)?.code === "ERR_AUDIO_BUSY";

/**
 * « Musique pendant le talkie », utile avec un casque Bluetooth.
 * Android : le casque n'est pris en canal d'appel que pendant les échanges.
 * iOS : il reste sur son canal musique, le micro est celui de l'iPhone.
 */
export const setMusicMode = (value: boolean) => native.setMusicMode(value);

/** Quelqu'un prend la parole : la sortie s'ouvre avant que sa voix n'arrive. */
export const prepare = () => native.prepare();

/** Hands a frame off the socket to the play-out buffer. */
export const receive = (frame: Uint8Array) => native.receive(frame);

/** Ends the current transmission; what is buffered still plays out. */
export const endStream = () => native.endStream();

/**
 * Opens the microphone and starts producing frames.
 *
 * @param streamId one press of the button — must match the id announced on the
 * control channel, or listeners treat the audio as belonging to nobody.
 */
export const startTransmitting = (streamId: number, bitrate = 24_000) =>
  native.startTransmitting(streamId >>> 0, bitrate);

export const stopTransmitting = () => native.stopTransmitting();

/** Every frame produced while transmitting, ready for the wire as it is. */
export const onFrame = (listener: (frame: Uint8Array) => void) =>
  native.addListener("onFrame", ({ frame }) => listener(frame));

/**
 * Play-out counters. Worth logging from a real shift: `targetMs` can only
 * honestly be chosen from what a real network did, not guessed at a desk.
 */
export function stats(): PlayoutStats {
  const [received = 0, played = 0, droppedLate = 0, droppedFull = 0, underruns = 0, concealed = 0] =
    native.stats();
  return { received, played, droppedLate, droppedFull, underruns, concealed };
}

export const stop = () => native.stop();

/**
 * Asks for the microphone.
 *
 * Neither platform prompts on its own here. `AudioRecord` simply fails to
 * initialise without the permission — the kind of silence that takes a day to
 * diagnose — and `AVAudioEngine` records nothing. WebRTC used to ask
 * implicitly through `getUserMedia`; nothing does now, so it is explicit.
 *
 * Cheap when already granted, which is the common case after the first press.
 */
export async function requestMicrophone(): Promise<boolean> {
  if (Platform.OS === "ios") {
    // AVAudioSession both asks and reports, so the native side owns it.
    return (await native.requestMicrophone?.()) ?? false;
  }

  const permission = PermissionsAndroid.PERMISSIONS.RECORD_AUDIO;
  const granted =
    (await PermissionsAndroid.check(permission)) ||
    (await PermissionsAndroid.request(permission)) === PermissionsAndroid.RESULTS.GRANTED;

  // Asked alongside, not instead: it is what lets the voice reach a Bluetooth
  // headset, and what makes the *headset's* microphone the one being recorded.
  // Refusing it is not fatal — the audio falls back to the loudspeaker — so it
  // never gates the answer below.
  void requestBluetoothRouting();

  return granted;
}

/**
 * Asks for BLUETOOTH_CONNECT, which since Android 12 is what allows routing
 * voice to a headset.
 *
 * Best effort, and deliberately not awaited by the caller: a rider who refuses
 * it must still be able to talk, out of the loudspeaker. The engine checks the
 * permission itself before touching a Bluetooth device, so a refusal degrades
 * instead of failing.
 */
export async function requestBluetoothRouting(): Promise<boolean> {
  if (Platform.OS !== "android" || Platform.Version < 31) return true;

  const permission = PermissionsAndroid.PERMISSIONS.BLUETOOTH_CONNECT;
  if (!permission) return true;

  try {
    if (await PermissionsAndroid.check(permission)) return true;
    return (await PermissionsAndroid.request(permission)) === PermissionsAndroid.RESULTS.GRANTED;
  } catch {
    return false;
  }
}
