import * as audio from "@raucheacho/goul-audio-native";

/**
 * Un talkie-walkie (push-to-talk) sur le moteur audio de goul.
 *
 * `@raucheacho/goul-audio-native` est le moteur, sans métier. Ce paquet en
 * fait un talkie, avec les choix qui vont avec :
 *
 * - le haut-parleur par défaut, jamais l'écouteur (un casque passe devant) ;
 * - une transmission à la fois, la nouvelle remplaçant l'ancienne ;
 * - la pause pendant l'appel d'une autre app (téléphone, WhatsApp), puis la
 *   reprise seule ;
 * - le « mode musique » pour les casques Bluetooth ;
 * - un bip quand la parole est donnée et que le casque a dû basculer.
 *
 * Frames arrive here already framed and leave the same way — this module never
 * sees a socket, and the socket never sees a sample.
 */

export type { PlayoutStats } from "@raucheacho/goul-audio-native";

/** La sortie tenue pendant le silence, en mode musique (Android). */
const MUSIC_IDLE_MS = 10_000;

/** Le plus long qu'on attende le canal d'appel d'un casque avant le bip. */
const HEADSET_READY_MS = 1_500;

const BEEP_MS = 120;

let musicMode = false;

/** Une émission en cours : le bip n'a de sens que tant qu'elle dure. */
let transmission = 0;

/** Samples in one 20 ms frame. */
export const frameSamples = audio.frameSamples;

/** 48 kHz. */
export const sampleRate = audio.sampleRate;

function applyMusicMode() {
  audio.setReleaseWhenIdle(musicMode ? MUSIC_IDLE_MS : 0);
  audio.setBluetoothCallChannel(!musicMode);
}

/**
 * Starts playback. No microphone permission involved — someone must hear their
 * team whether or not they can answer.
 *
 * Rend `true` si elle démarre en pause : un appel (téléphone, WhatsApp) tient
 * l'audio. Ce n'est pas une erreur ; elle reprend seule, et `onAudioState` le dit.
 */
export function startListening(targetMs = 120, maxMs = 400) {
  audio.setRoute("speaker");
  audio.setPauseOnInterruption(true);
  applyMusicMode();
  return audio.startListening({ targetMs, maxMs });
}

/**
 * La pause pendant un appel, puis la reprise. Un appel qui arrive en pleine
 * émission coupe aussi le micro : la parole est alors à rendre.
 */
export const onAudioState = (listener: (paused: boolean) => void) =>
  audio.onAudioState((paused) => {
    if (paused) transmission++;
    listener(paused);
  });

/** Le refus d'ouvrir le micro parce qu'un appel tient l'audio. */
export const isAudioBusy = audio.isAudioBusy;

/**
 * « Musique pendant le talkie », utile avec un casque Bluetooth.
 * Android : le casque n'est pris en canal d'appel que pendant les échanges.
 * iOS : il reste sur son canal musique, le micro est celui de l'iPhone.
 */
export function setMusicMode(value: boolean) {
  musicMode = value;
  applyMusicMode();
}

/** Quelqu'un prend la parole : la sortie s'ouvre avant que sa voix n'arrive. */
export const prepare = () => audio.prepare();

/** Hands a frame off the socket to the play-out buffer. */
export const receive = (frame: Uint8Array) => audio.receive(frame);

/** Ends the current transmission; what is buffered still plays out. */
export const endStream = () => audio.endStream();

/**
 * Opens the microphone and starts producing frames.
 *
 * En mode musique, la sortie s'ouvre avec le micro : un bip dit que la parole
 * est donnée, une fois le casque passé sur son canal d'appel (Android).
 *
 * @param streamId one press of the button — must match the id announced on the
 * control channel, or listeners treat the audio as belonging to nobody.
 */
export async function startTransmitting(streamId: number, bitrate = 24_000): Promise<void> {
  const id = ++transmission;
  const opened = await audio.startTransmitting(streamId, bitrate);
  if (!opened) return;
  void audio.awaitOutputReady(HEADSET_READY_MS).then(() => {
    if (transmission === id) audio.playTone(BEEP_MS);
  });
}

export function stopTransmitting() {
  transmission++;
  return audio.stopTransmitting();
}

/** Every frame produced while transmitting, ready for the wire as it is. */
export const onFrame = audio.onFrame;

/**
 * Play-out counters. Worth logging from a real shift: `targetMs` can only
 * honestly be chosen from what a real network did, not guessed at a desk.
 */
export const stats = audio.stats;

export function stop() {
  transmission++;
  return audio.stop();
}

/** Asks for the microphone (and, on Android 12+, Bluetooth routing). */
export const requestMicrophone = audio.requestMicrophone;

/** Asks for BLUETOOTH_CONNECT, best effort: a refusal falls back to the loudspeaker. */
export const requestBluetoothRouting = audio.requestBluetoothRouting;
