package expo.modules.goulaudio

import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

/**
 * Le module Expo : ce que JavaScript appelle.
 *
 * Deliberately thin. Audio never crosses into JavaScript as samples — only as
 * encoded frames, on their way to the WebSocket and back. Everything with a
 * deadline happens on the two threads in [AudioEngine].
 *
 * The socket stays in JavaScript on purpose: it is already there, it already
 * reconnects, and it already knows about the floor. Duplicating it in Kotlin
 * would mean two implementations of the same protocol on the same device.
 */
class GoulAudioModule : Module() {

  private var engine: AudioEngine? = null

  /** Retenu ici : le réglage peut arriver avant la session. */
  private var releaseWhenIdle = false

  override fun definition() = ModuleDefinition {
    Name("GoulAudio")

    // One event, fired about fifty times a second while transmitting. Each
    // payload is one encoded frame, header included, ready to go on the wire
    // exactly as it is.
    //
    // `onAudioState` : la pause pendant un appel, puis la reprise.
    Events("onFrame", "onAudioState")

    Function("frameSamples") { GoulAudioNative.frameSamples }
    Function("sampleRate") { GoulAudioNative.sampleRate }

    /**
     * Starts listening. Needs no microphone permission. Rend vrai si la
     * réception démarre en pause, un appel tenant l'audio.
     */
    AsyncFunction("startListening") { targetMs: Int, maxMs: Int ->
      val instance = engine ?: AudioEngine(
        appContext.reactContext ?: throw IllegalStateException("Contexte Android indisponible."),
        onFrame = { frame -> sendEvent("onFrame", mapOf("frame" to frame)) },
        onPause = { paused -> sendEvent("onAudioState", mapOf("paused" to paused)) },
      ).also { engine = it }

      instance.setReleaseWhenIdle(releaseWhenIdle)
      instance.startPlayback(targetMs, maxMs)
    }

    /** Mode musique : la sortie n'est tenue que pendant les échanges. */
    Function("setMusicMode") { value: Boolean ->
      releaseWhenIdle = value
      engine?.setReleaseWhenIdle(value)
    }

    /** Une voix s'annonce (floor pris) : ouvre la sortie avant qu'elle n'arrive. */
    Function("prepare") {
      engine?.prepare()
    }

    /** Hands an arriving frame to the play-out buffer. */
    Function("receive") { frame: ByteArray ->
      engine?.receive(frame)
    }

    /** The current transmission is over; what is buffered still plays out. */
    Function("endStream") {
      engine?.endStream()
    }

    /**
     * Opens the microphone and starts producing frames.
     *
     * `streamId` identifies this press and must match the one announced on the
     * control channel, or listeners will treat the audio as belonging to
     * nobody.
     */
    AsyncFunction("startTransmitting") { streamId: Int, bitrate: Int ->
      engine?.startCapture(streamId, bitrate)
    }

    AsyncFunction("stopTransmitting") {
      engine?.stopCapture()
    }

    /** received, played, droppedLate, droppedFull, underruns, concealed. */
    Function("stats") {
      engine?.stats()?.toList() ?: emptyList<Int>()
    }

    AsyncFunction("stop") {
      engine?.release()
      engine = null
    }

    // A reload in development leaves the threads and the microphone running
    // otherwise, and the next reload cannot reopen either.
    OnDestroy {
      engine?.release()
      engine = null
    }
  }
}
