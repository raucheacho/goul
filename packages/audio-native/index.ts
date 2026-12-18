import { requireNativeModule } from "expo-modules-core";
import { PermissionsAndroid, Platform } from "react-native";

/**
 * Le moteur audio de goul sur le téléphone : bas niveau, sans métier.
 *
 * Il capte le micro en trames, joue une voix ou en mélange plusieurs, choisit
 * une sortie et signale ce qui arrive. *Quand* s'en servir — un talkie
 * (`@raucheacho/goul-talkie`), un appel, un vocal, un salon audio — est
 * l'affaire de l'app.
 *
 * Frames arrive here already framed and leave the same way — this module never
 * sees a socket, and the socket never sees a sample. The codec, the frame
 * format and the play-out buffer are the same Zig core the browser runs.
 */

export interface PlayoutStats {
  received: number;
  played: number;
  /** Frames thrown away to stay live after a network stall. */
  droppedLate: number;
  droppedFull: number;
  underruns: number;
  /** Frames rebuilt to cover a gap (FEC or concealment). */
  concealed: number;
}

/**
 * Où va la voix. Un casque ou des écouteurs branchés passent toujours devant.
 *
 * - `speaker` : le haut-parleur, jamais l'écouteur (iOS : `.videoChat`, la
 *   musique des autres apps continue) ;
 * - `earpiece` : l'écouteur, comme un appel téléphonique ;
 * - `loudspeaker` : le haut-parleur au lieu de l'écouteur, le bouton
 *   « haut-parleur » d'un appel (iOS : `.voiceChat`).
 */
export type Route = "speaker" | "earpiece" | "loudspeaker";

/** La sortie effective : de quoi gérer un capteur de proximité, par exemple. */
export type Output = "speaker" | "earpiece" | "headset" | "bluetooth" | "none";

export interface ListenOptions {
  /** Audio to gather before playback starts. Default 120. */
  targetMs?: number;
  /** Past this, frames are dropped rather than played late. Default 400. */
  maxMs?: number;
  /**
   * Hear several transmissions at once, mixed (1 to 16) — a group call, a live
   * audio room. Absent: one at a time, a new one replacing the last (a
   * push-to-talk channel, a call between two).
   */
  voices?: number;
}

/** The most voices the mix can hear at once. */
export const MAX_VOICES = 16;

interface Native {
  frameSamples(): number;
  sampleRate(): number;

  startListening(targetMs: number, maxMs: number, voices: number): Promise<boolean>;
  receive(frame: Uint8Array): void;
  endStream(streamId: number | null): void;
  speakers(): number[];

  startTransmitting(streamId: number, bitrate: number): Promise<boolean>;
  stopTransmitting(): Promise<void>;

  setRoute(route: Route): void;
  output(): Output;
  setPauseOnInterruption(value: boolean): void;
  setReleaseWhenIdle(ms: number): void;
  setBluetoothCallChannel(value: boolean): void;
  prepare(): void;
  awaitOutputReady(timeoutMs: number): Promise<void>;
  playTone(durationMs: number): void;

  stats(): number[];
  stop(): Promise<void>;
  /** iOS only — Android goes through PermissionsAndroid. */
  requestMicrophone?(): Promise<boolean>;

  addListener(event: "onFrame", listener: (payload: { frame: Uint8Array }) => void): Subscription;
  addListener(event: "onAudioState", listener: (payload: { paused: boolean }) => void): Subscription;
  addListener(event: "onRoute", listener: (payload: { output: Output }) => void): Subscription;
}

interface Subscription {
  remove(): void;
}

const native = requireNativeModule<Native>("GoulAudio");

/** Samples in one 20 ms frame. */
export const frameSamples = () => native.frameSamples();

/** 48 kHz. */
export const sampleRate = () => native.sampleRate();

// ── Réception ───────────────────────────────────────────────────────────────

/**
 * Starts playback. No microphone permission involved.
 *
 * Rend `true` si elle démarre en pause : un appel d'une autre app tient
 * l'audio. Ce n'est pas une erreur ; elle reprend seule, et `onAudioState`
 * le dit (voir `setPauseOnInterruption`).
 */
export const startListening = ({ targetMs = 120, maxMs = 400, voices = 0 }: ListenOptions = {}) =>
  native.startListening(targetMs, maxMs, voices);

/** Hands a frame off the socket to the play-out buffer, or to the mix. */
export const receive = (frame: Uint8Array) => native.receive(frame);

/**
 * Ends a transmission; what is buffered still plays out. With `voices`,
 * `streamId` says which one (absent: all of them).
 */
export const endStream = (streamId?: number) =>
  native.endStream(streamId === undefined ? null : streamId | 0);

/** With `voices`: the stream ids heard in the last frame played. */
export const speakers = () => native.speakers().map((id) => id >>> 0);

// ── Émission ────────────────────────────────────────────────────────────────

/**
 * Opens the microphone and starts producing frames (`onFrame`).
 *
 * Résout `true` si la sortie a dû s'ouvrir pour l'occasion (voir
 * `setReleaseWhenIdle`) : de quoi attendre le casque (`awaitOutputReady`)
 * avant un bip, par exemple. Rejette avec `ERR_AUDIO_BUSY` pendant l'appel
 * d'une autre app (`isAudioBusy`).
 *
 * @param streamId identifies the transmission, and must match the id announced
 * on the control channel. Any 32-bit id, signed or not: the same bits go on
 * the wire.
 */
export const startTransmitting = (streamId: number, bitrate = 24_000) =>
  // Signé (`| 0`) : Kotlin le reçoit en `Int`, et la conversion d'Expo
  // plafonne un non-signé à 2^31 - 1 au lieu de garder les bits.
  native.startTransmitting(streamId | 0, bitrate);

export const stopTransmitting = () => native.stopTransmitting();

/** Every frame produced while transmitting, ready for the wire as it is. */
export const onFrame = (listener: (frame: Uint8Array) => void) =>
  native.addListener("onFrame", ({ frame }) => listener(frame));

// ── Sortie et session ───────────────────────────────────────────────────────

/** Choisit la sortie (voir `Route`), en cours de session compris. */
export const setRoute = (route: Route) => native.setRoute(route);

/** La sortie effective en ce moment. */
export const output = () => native.output();

/** La sortie effective, à chaque changement. */
export const onRoute = (listener: (output: Output) => void) =>
  native.addListener("onRoute", ({ output }) => listener(output));

/**
 * Se mettre en pause pendant l'appel d'une autre app (téléphone, WhatsApp) et
 * reprendre seul ensuite. Vrai par défaut.
 */
export const setPauseOnInterruption = (value: boolean) => native.setPauseOnInterruption(value);

/** La pause pendant l'appel d'une autre app, puis la reprise. */
export const onAudioState = (listener: (paused: boolean) => void) =>
  native.addListener("onAudioState", ({ paused }) => listener(paused));

/** Le refus d'ouvrir le micro parce qu'un appel d'une autre app tient l'audio. */
export const isAudioBusy = (cause: unknown) =>
  (cause as { code?: unknown } | null)?.code === "ERR_AUDIO_BUSY";

/**
 * Android : ne tenir la sortie (mode communication, casque en canal d'appel)
 * que pendant l'activité, et la rendre après `ms` de silence. 0 (défaut) : la
 * tenir toute la session. Sans effet sur iOS.
 */
export const setReleaseWhenIdle = (ms: number) => native.setReleaseWhenIdle(ms);

/**
 * iOS, route `speaker` : prendre le canal d'appel d'un casque Bluetooth (vrai,
 * défaut ; son micro, en mono) ou le laisser sur son canal musique (faux ; le
 * micro de l'iPhone). Sans effet sur Android.
 */
export const setBluetoothCallChannel = (value: boolean) => native.setBluetoothCallChannel(value);

/** Ouvre la sortie maintenant, avant qu'une voix n'arrive (`setReleaseWhenIdle`). */
export const prepare = () => native.prepare();

/**
 * Résout quand la sortie peut porter un son sans le perdre : tout de suite,
 * sauf avec un casque Bluetooth dont le canal d'appel s'établit (au plus
 * `timeoutMs`).
 */
export const awaitOutputReady = (timeoutMs = 1_500) => native.awaitOutputReady(timeoutMs);

/** Android : un bip court sur le canal de la voix. Sans effet sur iOS. */
export const playTone = (durationMs = 120) => native.playTone(durationMs);

// ── Le reste ────────────────────────────────────────────────────────────────

/**
 * Play-out counters. `targetMs` can only honestly be chosen from what a real
 * network did, not guessed at a desk.
 */
export function stats(): PlayoutStats {
  const [received = 0, played = 0, droppedLate = 0, droppedFull = 0, underruns = 0, concealed = 0] =
    native.stats();
  return { received, played, droppedLate, droppedFull, underruns, concealed };
}

/** Releases everything: microphone, playback, route. */
export const stop = () => native.stop();

/** Le refus de démarrer parce que l'app tient le moteur en natif (un appel). */
export const isEngineReserved = (cause: unknown) =>
  (cause as { code?: unknown } | null)?.code === "ERR_ENGINE_RESERVED";

/**
 * Asks for the microphone. Neither platform prompts on its own here:
 * `AudioRecord` simply fails without the permission, and `AVAudioEngine`
 * records nothing.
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
  // headset. Refusing it is not fatal, so it never gates the answer.
  void requestBluetoothRouting();

  return granted;
}

/**
 * Asks for BLUETOOTH_CONNECT, which since Android 12 is what allows routing
 * voice to a headset. Best effort: the engine checks the permission itself
 * before touching a Bluetooth device, so a refusal degrades instead of failing.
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
