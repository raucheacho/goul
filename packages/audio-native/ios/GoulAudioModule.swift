import AVFoundation
import ExpoModulesCore

/// Le module Expo, côté iOS.
///
/// The same surface as the Android one, and just as thin: audio never crosses
/// into JavaScript as samples, only as encoded frames on their way to the
/// socket and back. Everything with a deadline happens in `AudioEngine`.
public class GoulAudioModule: Module {

  private var engine: AudioEngine?

  /// Retenu ici : le réglage peut arriver avant la session.
  private var musicMode = false

  public func definition() -> ModuleDefinition {
    Name("GoulAudio")

    // One event, about fifty times a second while transmitting. Each payload
    // is one encoded frame, ready for the wire exactly as it is.
    //
    // `onAudioState` : la pause pendant un appel, puis la reprise.
    Events("onFrame", "onAudioState")

    Function("frameSamples") { Int(goul_frame_samples()) }
    Function("sampleRate") { Int(goul_sample_rate()) }

    /// Starts listening. Needs no microphone permission. Rend vrai si la
    /// réception démarre en pause, un appel tenant l'audio.
    AsyncFunction("startListening") { (targetMs: Int, maxMs: Int) -> Bool in
      let instance = self.engine ?? AudioEngine(
        onFrame: { [weak self] frame in
          self?.sendEvent("onFrame", ["frame": frame])
        },
        onPause: { [weak self] paused in
          self?.sendEvent("onAudioState", ["paused": paused])
        }
      )
      self.engine = instance
      instance.setMusicMode(self.musicMode)
      return try instance.startListening(targetMs: UInt32(targetMs), maxMs: UInt32(maxMs))
    }

    Function("setMusicMode") { (value: Bool) in
      self.musicMode = value
      self.engine?.setMusicMode(value)
    }

    // Rien à préparer : la session ne s'arrête pas entre les messages.
    Function("prepare") {}

    Function("receive") { (frame: Data) in
      self.engine?.receive(frame)
    }

    Function("endStream") {
      self.engine?.endStream()
    }

    /// Opens the microphone and starts producing frames.
    AsyncFunction("startTransmitting") { (streamId: Int, bitrate: Int) in
      try self.engine?.startTransmitting(streamId: UInt32(truncatingIfNeeded: streamId),
                                         bitrate: Int32(bitrate))
    }

    AsyncFunction("stopTransmitting") {
      self.engine?.stopTransmitting()
    }

    Function("stats") {
      self.engine?.stats().map { Int($0) } ?? []
    }

    AsyncFunction("stop") {
      self.engine?.release()
      self.engine = nil
    }

    /// iOS prompts on first use rather than on request, so this both asks and
    /// reports. Android needs the explicit request; here the two collapse.
    AsyncFunction("requestMicrophone") { (promise: Promise) in
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        promise.resolve(granted)
      }
    }

    OnDestroy {
      self.engine?.release()
      self.engine = nil
    }
  }
}

@objc(GoulAudioModuleKeep)
private class GoulAudioModuleKeep: NSObject {}