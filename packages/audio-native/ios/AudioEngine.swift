import AVFoundation
import ExpoModulesCore
import GoulAudioCore
import UIKit

/// Les deux bouts de la chaîne audio, sur iPhone.
///
/// `AVAudioSourceNode` is the exact counterpart of the browser's playback
/// worklet: a render callback the system calls on the audio thread whenever it
/// needs samples. The play-out buffer is pulled from there and nowhere else,
/// which is what keeps it on the audio clock rather than on a timer.
///
/// The voice processing is Apple's. `setVoiceProcessingEnabled` turns on the
/// same echo cancellation, noise suppression and gain control that a phone call
/// uses — the DSP we deliberately do not write ourselves.
final class AudioEngine {

  /// One press of the button lasts far longer than one buffer; a little slack
  /// absorbs a scheduling hiccup without adding audible delay.
  private static let bufferFrames: AVAudioFrameCount = 4

  private let engine = AVAudioEngine()
  private var source: AVAudioSourceNode?
  private var converter: AVAudioConverter?

  private let onFrame: (Data) -> Void
  private let frameSamples: Int
  private let sampleRate: Double

  /// The scratch buffers are shared with the encoder and the decoder, so the
  /// render callback and the capture tap must never be inside one at once.
  private let lock = NSLock()

  private var listening = false
  private var transmitting = false

  /// « Musique pendant le talkie » : le casque reste sur son canal musique
  /// (A2DP, stéréo) au lieu du canal d'appel (HFP, mono). Le micro est alors
  /// celui de l'iPhone. La session ne s'arrête jamais entre les messages : sur
  /// iOS, c'est elle qui garde l'app éveillée en arrière-plan.
  private var musicMode = false

  /// Carried between taps: the microphone does not deliver whole frames.
  private var pending: [Int16] = []

  /// Un appel (téléphone, WhatsApp, FaceTime) tient l'audio : iOS refuse la
  /// session, ou l'interrompt si elle tournait. Le talkie se met alors en
  /// pause au lieu d'échouer, et reprend seul quand l'audio se libère.
  private var paused = false
  private let onPause: (Bool) -> Void
  private var observers: [NSObjectProtocol] = []
  private var resumeWork: DispatchWorkItem?

  /// La session, le moteur et ces drapeaux ne bougent que sur cette file : les
  /// appels du JS et les notifications d'iOS arrivent de fils différents.
  private let queue = DispatchQueue(label: "goul.audio.session")

  init(onFrame: @escaping (Data) -> Void, onPause: @escaping (Bool) -> Void) {
    self.onFrame = onFrame
    self.onPause = onPause
    self.frameSamples = Int(goul_frame_samples())
    self.sampleRate = Double(goul_sample_rate())
    pending.reserveCapacity(frameSamples * 2)
  }

  // MARK: - Session

  /// `playAndRecord` with `.videoChat`, **not** `.voiceChat`.
  ///
  /// Both enable the system's voice processing, but `.voiceChat` is a
  /// telephone: it pins the route to the earpiece and silently ignores
  /// `.defaultToSpeaker`. `.videoChat` is the one that defaults to the
  /// loudspeaker while keeping the same echo cancellation — which is what a
  /// radio in a handlebar mount needs.
  ///
  /// Headphones and Bluetooth still win: `.defaultToSpeaker` replaces the
  /// receiver, it does not override a route the rider deliberately chose.
  ///
  /// Configured once, at the start of a session. Reconfiguring an audio
  /// session on the press path stalls capture — a lesson this project already
  /// learned once, when late haptics and sped-up audio turned out to be a
  /// session being reconfigured on every press.
  ///
  /// `.mixWithOthers` : sans lui la session est exclusive et iOS arrête la
  /// musique des autres apps tant que le talkie est ouvert. Elle est baissée
  /// pendant les voix seulement (voir `buildGraph`).
  private func configureSession() throws {
    var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
    // Les deux canaux autorisés, iOS prend celui d'appel : tout passe en mono.
    if !musicMode { options.insert(.allowBluetooth) }

    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .videoChat, options: options)
    try session.setPreferredSampleRate(sampleRate)
    try session.setPreferredIOBufferDuration(0.02)
  }

  /// Active la session et démarre le moteur. Faux si un appel tient l'audio.
  ///
  /// Pendant un appel, iOS refuse la session (`cannotInterruptOthers`) : l'appel
  /// a la priorité et rien ne permet de passer outre. C'est voulu, et ce n'est
  /// pas une panne : l'app l'affichait pourtant comme une exception brute, et
  /// restait hors ligne jusqu'au redémarrage.
  private func activate() throws -> Bool {
    do {
      try AVAudioSession.sharedInstance().setActive(true)
    } catch {
      return false
    }
    if source == nil { try buildGraph() }
    if !engine.isRunning {
      do { try engine.start() } catch { return false }
    }
    return true
  }

  /// Le réglage peut changer en pleine session : hors appui, pas pendant.
  func setMusicMode(_ value: Bool) {
    queue.async { [self] in
      guard musicMode != value else { return }
      musicMode = value
      guard listening, !transmitting else { return }
      try? configureSession()
    }
  }

  private func setPaused(_ value: Bool) {
    guard paused != value else { return }
    paused = value
    onPause(value)
  }

  /// Réessaie toutes les deux secondes tant que l'audio est pris. Un essai
  /// pendant l'appel échoue sans le déranger.
  private func scheduleResume() {
    resumeWork?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.resume() }
    resumeWork = work
    queue.asyncAfter(deadline: .now() + 2, execute: work)
  }

  private func resume() {
    guard listening, paused else { return }
    if (try? activate()) == true {
      setPaused(false)
    } else {
      scheduleResume()
    }
  }

  /// Un appel qui arrive coupe la session : iOS arrête le moteur et ne le
  /// relance pas. Sans ceci, le talkie restait muet après l'appel.
  ///
  /// La fin d'interruption n'arrive pas toujours (app suspendue entre-temps) :
  /// le retour au premier plan relance aussi, en plus des essais espacés.
  private func observeSession() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default

    observers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance(),
      queue: nil
    ) { [weak self] note in
      guard
        let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
        let type = AVAudioSession.InterruptionType(rawValue: raw)
      else { return }
      self?.queue.async { self?.interrupted(type) }
    })

    observers.append(center.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.queue.async { self?.resume() }
    })
  }

  private func interrupted(_ type: AVAudioSession.InterruptionType) {
    guard listening else { return }
    switch type {
    case .began:
      // Le micro se referme : un appui en cours s'arrête là, et le JS rend la
      // parole en recevant la pause.
      stopTransmittingNow()
      setPaused(true)
      scheduleResume()
    case .ended:
      resume()
    @unknown default:
      break
    }
  }

  // MARK: - Réception

  /// Ouvre la réception. Rend vrai si elle démarre en pause, un appel tenant
  /// l'audio : elle reprendra seule, et `onPause(false)` le dira.
  func startListening(targetMs: UInt32, maxMs: UInt32) throws -> Bool {
    try queue.sync {
      guard !listening else { return paused }

      let code = goul_recv_open(targetMs, maxMs)
      guard code == GOUL_OK else {
        throw GoulAudioError.core("goul_recv_open", code)
      }

      do {
        try configureSession()
      } catch {
        goul_recv_close()
        throw error
      }

      listening = true
      observeSession()

      do {
        if try !activate() {
          setPaused(true)
          scheduleResume()
        }
      } catch {
        stopListeningNow()
        throw error
      }
      return paused
    }
  }

  /// Le graphe de lecture, monté une fois par session.
  private func buildGraph() throws {
    // Enabled here, before the engine starts, and never afterwards.
    //
    // Turning voice processing on swaps the input node's underlying audio unit
    // and changes its format. Doing that on a running engine — which is what
    // the press path used to do — left `installTap` posting a format the node
    // no longer had, and AVAudioEngine answers that with an assertion, not an
    // error. The app simply disappeared.
    try? engine.inputNode.setVoiceProcessingEnabled(true)

    // Le traitement de la voix baisse les autres sons tant qu'il tourne. Depuis
    // iOS 17, seulement quand une voix passe, et au minimum.
    if #available(iOS 17.0, *) {
      engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
        AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: true, duckingLevel: .min)
    }

    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
      )
    else { throw GoulAudioError.format }

    let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList in
      guard let self else { return noErr }
      return self.render(frameCount: Int(frameCount), into: audioBufferList)
    }

    source = node
    engine.attach(node)
    engine.connect(node, to: engine.mainMixerNode, format: format)
  }

  /// The render callback. Runs on the audio thread: it allocates nothing,
  /// takes no unbounded lock, and always returns something to play.
  private func render(frameCount: Int, into list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
    let buffers = UnsafeMutableAudioBufferListPointer(list)
    guard let out = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else {
      return noErr
    }

    var written = 0
    while written < frameCount {
      let samples = lock.withLock { () -> Int in
        Int(goul_recv_pull(goul_pcm_buffer(), size_t(frameSamples)))
      }

      // Silence rather than nothing: the buffer is filling, or the
      // transmission is over. Either way the callback owes the system a
      // full buffer.
      guard samples > 0 else {
        for i in written..<frameCount { out[i] = 0 }
        return noErr
      }

      let take = min(samples, frameCount - written)
      let pcm = goul_pcm_buffer()!
      for i in 0..<take {
        out[written + i] = Float(pcm[i]) / 32768.0
      }
      written += take

      // A 20 ms frame is 960 samples and a render quantum is whatever the
      // system asks for; leftovers are dropped rather than carried, because
      // carrying them would mean a second buffer in the render callback.
      if take < samples { break }
    }

    if written < frameCount {
      for i in written..<frameCount { out[i] = 0 }
    }
    return noErr
  }

  func receive(_ frame: Data) {
    // En pause, rien ne joue : ce qui arrive serait entendu en retard, après l'appel.
    guard listening, !paused else { return }
    lock.withLock {
      let capacity = Int(goul_frame_buffer_cap())
      guard frame.count <= capacity, let destination = goul_frame_buffer() else { return }
      frame.copyBytes(to: destination, count: frame.count)
      _ = goul_recv_push(destination, size_t(frame.count))
    }
  }

  func endStream() {
    guard listening else { return }
    lock.withLock { goul_recv_end_stream() }
  }

  func stats() -> [UInt32] {
    lock.withLock {
      guard let out = goul_stats_buffer(), goul_recv_stats(out, 6) == 6 else {
        return [UInt32](repeating: 0, count: 6)
      }
      return (0..<6).map { out[$0] }
    }
  }

  func stopListening() {
    queue.sync { stopListeningNow() }
  }

  private func stopListeningNow() {
    guard listening else { return }
    listening = false
    paused = false

    resumeWork?.cancel()
    resumeWork = nil
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()

    engine.stop()
    if let node = source {
      engine.detach(node)
      source = nil
    }

    lock.withLock { goul_recv_close() }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  // MARK: - Émission

  func startTransmitting(streamId: UInt32, bitrate: Int32) throws {
    try queue.sync { try startTransmittingNow(streamId: streamId, bitrate: bitrate) }
  }

  private func startTransmittingNow(streamId: UInt32, bitrate: Int32) throws {
    guard !transmitting else { return }
    // Un appel tient l'audio : pas de micro, et le JS rend la parole.
    guard !paused else { throw AudioBusyException() }

    let code = goul_send_open(streamId, bitrate)
    guard code == GOUL_OK else {
      throw GoulAudioError.core("goul_send_open", code)
    }

    let input = engine.inputNode
    let hardware = input.inputFormat(forBus: 0)

    // A sample rate of zero means the input is not really there — almost
    // always a microphone permission that was never granted. Everything below
    // would assert rather than fail, so it is caught here.
    guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
      goul_send_close()
      throw GoulAudioError.noInput
    }

    guard
      let target = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: true
      ),
      let converter = AVAudioConverter(from: hardware, to: target)
    else {
      goul_send_close()
      throw GoulAudioError.format
    }

    self.converter = converter
    pending.removeAll(keepingCapacity: true)

    // `format: nil` asks the node for its own format rather than asserting one
    // matches. Voice processing can change it, and a mismatch here is an
    // assertion failure inside AVAudioEngine — a crash, not an error.
    input.installTap(
      onBus: 0,
      bufferSize: AVAudioFrameCount(frameSamples) * Self.bufferFrames,
      format: nil
    ) { [weak self] buffer, _ in
      self?.capture(buffer, with: converter, to: target)
    }

    if !engine.isRunning {
      do {
        try engine.start()
      } catch {
        // L'interruption n'est pas encore notifiée, mais l'appel est là.
        input.removeTap(onBus: 0)
        self.converter = nil
        goul_send_close()
        throw AudioBusyException()
      }
    }
    transmitting = true
  }

  private func capture(
    _ buffer: AVAudioPCMBuffer,
    with converter: AVAudioConverter,
    to target: AVAudioFormat
  ) {
    let ratio = target.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024

    guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
      return
    }

    var consumed = false
    var error: NSError?
    converter.convert(to: converted, error: &error) { _, status in
      if consumed {
        status.pointee = .noDataNow
        return nil
      }
      consumed = true
      status.pointee = .haveData
      return buffer
    }

    guard error == nil, let channel = converted.int16ChannelData?[0] else { return }

    pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))

    while pending.count >= frameSamples {
      let frame = encode(Array(pending.prefix(frameSamples)))
      pending.removeFirst(frameSamples)
      if let frame { onFrame(frame) }
    }
  }

  private func encode(_ samples: [Int16]) -> Data? {
    lock.withLock {
      guard let pcm = goul_pcm_buffer(), let out = goul_frame_buffer() else { return nil }
      pcm.update(from: samples, count: frameSamples)

      let length = goul_send_push(pcm, size_t(frameSamples), out, size_t(goul_frame_buffer_cap()))
      guard length > 0 else { return nil }

      return Data(bytes: out, count: Int(length))
    }
  }

  func stopTransmitting() {
    queue.sync { stopTransmittingNow() }
  }

  private func stopTransmittingNow() {
    guard transmitting else { return }
    transmitting = false

    engine.inputNode.removeTap(onBus: 0)
    converter = nil
    pending.removeAll(keepingCapacity: true)

    lock.withLock { goul_send_close() }
  }

  func release() {
    queue.sync {
      stopTransmittingNow()
      stopListeningNow()
    }
  }
}

/// Un appel tient l'audio. Le JS le reconnaît à son code, pas à son texte.
final class AudioBusyException: Exception, @unchecked Sendable {
  override var code: String { "ERR_AUDIO_BUSY" }
  override var reason: String { "L’audio est pris par un appel." }
}

enum GoulAudioError: Error, LocalizedError {
  case core(String, Int32)
  case format
  case noInput

  var errorDescription: String? {
    switch self {
    case let .core(name, code): return "\(name) : \(code)"
    case .format: return "Format audio indisponible."
    case .noInput: return "Micro indisponible. Vérifiez l’autorisation dans les réglages."
    }
  }
}

private extension NSLock {
  func withLock<T>(_ body: () -> T) -> T {
    lock()
    defer { unlock() }
    return body()
  }
}
