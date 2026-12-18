package expo.modules.goulaudio

import expo.modules.kotlin.Promise
import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

/**
 * Le module Expo : ce que JavaScript appelle.
 *
 * Deliberately thin. Audio never crosses into JavaScript as samples — only as
 * encoded frames, on their way to the socket and back. Everything with a
 * deadline happens on the two threads of [AudioEngine].
 *
 * The engine is the app's one engine ([AudioEngine.shared]). While a native
 * owner holds it ([AudioEngine.reserved] — an app's call engine, say), this
 * module leaves it alone: starting is refused, the rest is ignored.
 */
class GoulAudioModule : Module() {

  private val engine: AudioEngine
    get() = AudioEngine.shared(
      appContext.reactContext ?: throw IllegalStateException("Contexte Android indisponible.")
    )

  private val routeListener: (String) -> Unit = { output ->
    sendEvent("onRoute", mapOf("output" to output))
  }

  override fun definition() = ModuleDefinition {
    Name("GoulAudio")

    // `onFrame` : une trame encodée, une cinquantaine de fois par seconde
    // pendant l'émission, prête pour le réseau telle quelle.
    // `onAudioState` : la pause pendant l'appel d'une autre app, puis la reprise.
    // `onRoute` : la sortie effective à chaque changement.
    Events("onFrame", "onAudioState", "onRoute")

    OnCreate {
      val context = appContext.reactContext ?: return@OnCreate
      val shared = AudioEngine.shared(context)
      shared.onPause = { paused -> sendEvent("onAudioState", mapOf("paused" to paused)) }
      shared.addRouteListener(routeListener)
    }

    Function("frameSamples") { GoulAudioNative.frameSamples }
    Function("sampleRate") { GoulAudioNative.sampleRate }

    /**
     * Ouvre la réception : un flux à la fois (`voices` = 0), ou jusqu'à
     * `voices` entendus ensemble. Rend vrai si elle démarre en pause, un appel
     * d'une autre app tenant l'audio.
     */
    AsyncFunction("startListening") { targetMs: Int, maxMs: Int, voices: Int ->
      if (engine.reserved) throw EngineReserved()
      engine.startPlayback(targetMs, maxMs, voices)
    }

    Function("receive") { frame: ByteArray ->
      if (!engine.reserved) engine.receive(frame)
    }

    Function("endStream") { streamId: Int? ->
      if (!engine.reserved) engine.endStream(streamId)
    }

    Function("speakers") {
      engine.speakers().toList()
    }

    /** Ouvre le micro. Rend vrai si la sortie a dû s'ouvrir pour l'occasion. */
    AsyncFunction("startTransmitting") { streamId: Int, bitrate: Int ->
      if (engine.reserved) throw EngineReserved()
      engine.onFrame = { frame -> sendEvent("onFrame", mapOf("frame" to frame)) }
      engine.startCapture(streamId, bitrate)
    }

    AsyncFunction("stopTransmitting") {
      if (!engine.reserved) engine.stopCapture()
    }

    /** `speaker`, `earpiece` ou `loudspeaker` (voir [AudioEngine.Route]). */
    Function("setRoute") { route: String ->
      if (engine.reserved) return@Function
      engine.setRoute(
        when (route) {
          "earpiece" -> AudioEngine.Route.EARPIECE
          "loudspeaker" -> AudioEngine.Route.LOUDSPEAKER
          else -> AudioEngine.Route.SPEAKER
        }
      )
    }

    Function("output") { engine.output }

    Function("setPauseOnInterruption") { value: Boolean ->
      if (!engine.reserved) engine.setPauseOnInterruption(value)
    }

    /** 0 : sortie tenue toute la session ; sinon rendue après ce silence. */
    Function("setReleaseWhenIdle") { ms: Int ->
      if (!engine.reserved) engine.setReleaseWhenIdle(ms.toLong())
    }

    /** iOS seulement ; Android choisit le canal par la sortie. */
    Function("setBluetoothCallChannel") { _: Boolean -> }

    Function("prepare") {
      if (!engine.reserved) engine.prepare()
    }

    AsyncFunction("awaitOutputReady") { timeoutMs: Int, promise: Promise ->
      engine.awaitOutputReady(timeoutMs.toLong()) { promise.resolve(null) }
    }

    Function("playTone") { durationMs: Int ->
      if (!engine.reserved) engine.playTone(durationMs)
    }

    /** received, played, droppedLate, droppedFull, underruns, concealed. */
    Function("stats") {
      engine.stats().toList()
    }

    AsyncFunction("stop") {
      if (!engine.reserved) engine.release()
    }

    // A reload in development leaves the threads and the microphone running
    // otherwise, and the next reload cannot reopen either.
    OnDestroy {
      val context = appContext.reactContext ?: return@OnDestroy
      val shared = AudioEngine.shared(context)
      shared.removeRouteListener(routeListener)
      if (!shared.reserved) {
        shared.onPause = null
        shared.release()
      }
    }
  }
}

/** Un propriétaire natif (le moteur d'appel de l'app) tient le moteur. */
internal class EngineReserved :
  CodedException("ERR_ENGINE_RESERVED", "Le moteur audio est tenu par l’app (un appel en cours).", null)
