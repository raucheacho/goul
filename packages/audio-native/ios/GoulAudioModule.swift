import AVFoundation
import ExpoModulesCore

/// Le module Expo, côté iOS.
///
/// The same surface as the Android one, and just as thin: audio never crosses
/// into JavaScript as samples, only as encoded frames on their way to the
/// socket and back. Everything with a deadline happens in `AudioEngine`.
///
/// The engine is the app's one engine (`AudioEngine.shared`). While a native
/// owner holds it (`reserved` — an app's CallKit engine, say), this module
/// leaves it alone: starting is refused, the rest is ignored.
public class GoulAudioModule: Module {

  private var engine: AudioEngine { AudioEngine.shared }
  private var routeListener: UUID?

  public func definition() -> ModuleDefinition {
    Name("GoulAudio")

    // `onFrame` : une trame encodée, une cinquantaine de fois par seconde
    // pendant l'émission, prête pour le réseau telle quelle.
    // `onAudioState` : la pause pendant l'appel d'une autre app, puis la reprise.
    // `onRoute` : la sortie effective à chaque changement.
    Events("onFrame", "onAudioState", "onRoute")

    OnCreate {
      self.engine.onPause = { [weak self] paused in
        self?.sendEvent("onAudioState", ["paused": paused])
      }
      self.routeListener = self.engine.addRouteListener { [weak self] output in
        self?.sendEvent("onRoute", ["output": output])
      }
    }

    Function("frameSamples") { Int(goul_frame_samples()) }
    Function("sampleRate") { Int(goul_sample_rate()) }

    /// Ouvre la réception : un flux à la fois (`voices` = 0), ou jusqu'à
    /// `voices` entendus ensemble. Rend vrai si elle démarre en pause.
    AsyncFunction("startListening") { (targetMs: Int, maxMs: Int, voices: Int) -> Bool in
      guard !self.engine.reserved else { throw EngineReserved() }
      return try self.engine.startListening(targetMs: UInt32(targetMs), maxMs: UInt32(maxMs), voices: voices)
    }

    Function("receive") { (frame: Data) in
      guard !self.engine.reserved else { return }
      self.engine.receive(frame)
    }

    Function("endStream") { (streamId: Int?) in
      guard !self.engine.reserved else { return }
      self.engine.endStream(streamId: streamId.map { UInt32(truncatingIfNeeded: $0) })
    }

    Function("speakers") {
      self.engine.speakers().map { Int($0) }
    }

    /// Ouvre le micro. Rend vrai si la sortie a dû s'ouvrir pour l'occasion.
    AsyncFunction("startTransmitting") { (streamId: Int, bitrate: Int) -> Bool in
      guard !self.engine.reserved else { throw EngineReserved() }
      self.engine.onFrame = { [weak self] frame in
        self?.sendEvent("onFrame", ["frame": frame])
      }
      return try self.engine.startTransmitting(
        streamId: UInt32(truncatingIfNeeded: streamId),
        bitrate: Int32(bitrate)
      )
    }

    AsyncFunction("stopTransmitting") {
      guard !self.engine.reserved else { return }
      self.engine.stopTransmitting()
    }

    /// `speaker`, `earpiece` ou `loudspeaker` (voir `AudioEngine.Route`).
    Function("setRoute") { (route: String) in
      guard !self.engine.reserved else { return }
      self.engine.setRoute(AudioEngine.Route(rawValue: route) ?? .speaker)
    }

    Function("output") { self.engine.output }

    Function("setPauseOnInterruption") { (value: Bool) in
      guard !self.engine.reserved else { return }
      self.engine.setPauseOnInterruption(value)
    }

    /// Android seulement : sur iOS la session reste ouverte toute l'écoute
    /// (c'est elle qui garde l'app éveillée en arrière-plan).
    Function("setReleaseWhenIdle") { (_: Int) in }

    Function("setBluetoothCallChannel") { (value: Bool) in
      guard !self.engine.reserved else { return }
      self.engine.setBluetoothCallChannel(value)
    }

    /// Rien à ouvrir : la session ne s'arrête pas entre deux échanges.
    Function("prepare") {}

    AsyncFunction("awaitOutputReady") { (timeoutMs: Int, promise: Promise) in
      self.engine.awaitOutputReady(timeoutMs: timeoutMs) { promise.resolve(nil) }
    }

    /// Android seulement pour l'instant.
    Function("playTone") { (_: Int) in }

    Function("stats") {
      self.engine.stats().map { Int($0) }
    }

    AsyncFunction("stop") {
      guard !self.engine.reserved else { return }
      self.engine.release()
    }

    /// iOS prompts on first use rather than on request, so this both asks and
    /// reports.
    AsyncFunction("requestMicrophone") { (promise: Promise) in
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        promise.resolve(granted)
      }
    }

    OnDestroy {
      if let id = self.routeListener { self.engine.removeRouteListener(id) }
      guard !self.engine.reserved else { return }
      self.engine.onPause = nil
      self.engine.release()
    }
  }
}

/// Un propriétaire natif (le moteur d'appel de l'app) tient le moteur.
final class EngineReserved: Exception, @unchecked Sendable {
  override var code: String { "ERR_ENGINE_RESERVED" }
  override var reason: String { "Le moteur audio est tenu par l’app (un appel en cours)." }
}

@objc(GoulAudioModuleKeep)
private class GoulAudioModuleKeep: NSObject {}
