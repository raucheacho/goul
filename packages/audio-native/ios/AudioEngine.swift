import AVFoundation
import ExpoModulesCore
import GoulAudioCore
import UIKit

/// Le moteur audio de goul sur iPhone : le micro et le haut-parleur, autour du
/// cœur.
///
/// Bas niveau, sans métier. Il sait capter le micro en trames, jouer une voix
/// ou en mélanger plusieurs, choisir une sortie, se mettre en pause pendant
/// l'appel d'une autre app, et signaler ce qui arrive. *Quand* s'en servir —
/// un talkie, un appel, un vocal, un salon audio — est l'affaire de l'app.
///
/// Un seul moteur par app (`shared`) : le cœur n'a qu'un état par sens. Il
/// s'utilise du JavaScript (module GoulAudio) comme du code natif d'une app
/// (un moteur d'appel CallKit, qui doit tenir sans JavaScript) ; `reserved`
/// dit qu'un propriétaire natif le tient.
///
/// `AVAudioSourceNode` is the counterpart of the browser's playback worklet: a
/// render callback the system calls on the audio thread whenever it needs
/// samples. The play-out buffer is pulled from there and nowhere else.
///
/// The voice processing is Apple's: `setVoiceProcessingEnabled` turns on the
/// echo cancellation, noise suppression and gain control a phone call uses.
public final class AudioEngine {

  public static let shared = AudioEngine()

  /// Où va la voix. Un casque ou des écouteurs passent toujours devant.
  public enum Route: String {
    /// Casque, sinon le haut-parleur ; jamais l'écouteur (`.videoChat`).
    case speaker
    /// Casque, sinon l'écouteur, comme un appel téléphonique (`.voiceChat`).
    case earpiece
    /// Le haut-parleur, au lieu de l'écouteur (`.voiceChat`, sortie forcée).
    case loudspeaker
  }

  // MARK: - Ce que l'app branche

  /// Chaque trame encodée pendant l'émission, prête pour le réseau.
  public var onFrame: ((Data) -> Void)?

  /// Vrai : un appel d'une autre app tient l'audio, tout est en pause.
  /// Faux : l'audio est rendu, la réception a repris.
  public var onPause: ((Bool) -> Void)?

  /// Un propriétaire natif tient le moteur (le moteur d'appel d'une app) : le
  /// module JavaScript n'y touche plus, et les interruptions sont son affaire.
  public var reserved = false

  private var routeListeners: [UUID: (String) -> Void] = [:]
  private let listenersLock = NSLock()

  /// La sortie effective à chaque changement : `speaker`, `earpiece`,
  /// `headset`, `bluetooth`, ou `none`. De quoi gérer le capteur de proximité,
  /// par exemple : c'est à l'app de le faire.
  @discardableResult
  public func addRouteListener(_ listener: @escaping (String) -> Void) -> UUID {
    let id = UUID()
    listenersLock.withLock { routeListeners[id] = listener }
    return id
  }

  public func removeRouteListener(_ id: UUID) {
    listenersLock.withLock { routeListeners[id] = nil }
  }

  /// La dernière sortie signalée.
  public private(set) var output = "none"

  public var isListening: Bool { listening }
  public var isTransmitting: Bool { transmitting }
  public var isPaused: Bool { paused }

  // MARK: - L'état

  /// One press of the button lasts far longer than one buffer.
  private static let bufferFrames: AVAudioFrameCount = 4

  private let engine = AVAudioEngine()
  private var source: AVAudioSourceNode?
  private var sink: AVAudioSinkNode?
  private var observers: [NSObjectProtocol] = []

  /// Conversion et encodage du micro, hors du fil audio. `converter`,
  /// `target` et `pending` n'y sont touchés que là.
  private let captureQueue = DispatchQueue(label: "goul.capture", qos: .userInteractive)
  private var converter: AVAudioConverter?
  private var target: AVAudioFormat?

  private let frameSamples: Int
  private let sampleRate: Double

  /// The scratch buffers are shared with the encoder and the decoder, so the
  /// render callback and the capture must never be inside one at once.
  private let lock = NSLock()

  private var listening = false
  private var transmitting = false

  /// Plusieurs voix mélangées (le nombre), ou 0 pour un seul flux à la fois.
  private var voices = 0

  private var route: Route = .speaker

  /// Avec un casque Bluetooth, prendre son canal d'appel (HFP, mono, son
  /// micro). Faux : il reste sur son canal musique (A2DP), et le micro est
  /// celui de l'iPhone. Route `.speaker` seulement.
  private var bluetoothCallChannel = true

  /// Se mettre en pause, et reprendre seul, pendant l'appel d'une autre app.
  private var pauseOnInterruption = true

  /// CallKit (ou l'app) active et désactive la session audio elle-même : le
  /// moteur ne fait alors que régler sa catégorie.
  private var managedSession = false

  /// Carried between taps: the microphone does not deliver whole frames.
  private var pending: [Int16] = []

  /// Decoded audio carried between render calls. A 20 ms frame is 960 samples
  /// and iOS asks for whatever its I/O buffer is — often 1024 or 512. What
  /// does not fit is played at the next call, never dropped. Touched only by
  /// the render callback (and reset while the engine is stopped).
  private let reservoir: UnsafeMutablePointer<Float>
  private var reservoirLength = 0
  private var reservoirRead = 0

  /// Un appel d'une autre app tient l'audio : iOS refuse la session, ou
  /// l'interrompt. Le moteur se met en pause au lieu d'échouer, et reprend
  /// seul quand l'audio se libère.
  private var paused = false
  private var resumeWork: DispatchWorkItem?

  /// La session, le moteur et ces drapeaux ne bougent que sur cette file : les
  /// appels de l'app et les notifications d'iOS arrivent de fils différents.
  private let queue = DispatchQueue(label: "goul.audio.session")
  private let queueKey = DispatchSpecificKey<Bool>()

  private init() {
    frameSamples = Int(goul_frame_samples())
    sampleRate = Double(goul_sample_rate())
    reservoir = UnsafeMutablePointer<Float>.allocate(capacity: Int(goul_frame_samples()))
    pending.reserveCapacity(frameSamples * 2)
    queue.setSpecific(key: queueKey, value: true)
  }

  /// Sur la file du moteur, sans s'y bloquer si on y est déjà.
  private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
    if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
    return try queue.sync(execute: body)
  }

  // MARK: - Réglages

  /// Choisit la sortie, en cours de session compris.
  public func setRoute(_ value: Route) {
    onQueue {
      let family = (route == .speaker) != (value == .speaker)
      route = value
      guard listening else { return }
      // `.videoChat` d'un côté, `.voiceChat` de l'autre : la catégorie change,
      // hors émission seulement (la régler en pleine émission bloque le micro).
      if family, !transmitting { try? configureSessionCategory() }
      applyRoute()
    }
  }

  public func setPauseOnInterruption(_ value: Bool) {
    onQueue { pauseOnInterruption = value }
  }

  /// Voir `bluetoothCallChannel`. Changé hors émission.
  public func setBluetoothCallChannel(_ value: Bool) {
    onQueue {
      guard bluetoothCallChannel != value else { return }
      bluetoothCallChannel = value
      guard listening, !transmitting else { return }
      try? configureSessionCategory()
    }
  }

  /// Règle la catégorie de la session sans l'activer : CallKit la règle avant
  /// d'activer la session lui-même (à la réponse, au départ d'un appel).
  public func prepareSession() {
    onQueue { try? configureSessionCategory() }
  }

  // MARK: - Session

  /// `playAndRecord`, dans l'un de deux modes.
  ///
  /// Route `.speaker` : `.videoChat`, **not** `.voiceChat`. Both enable the
  /// system's voice processing, but `.voiceChat` is a telephone: it pins the
  /// route to the earpiece and silently ignores `.defaultToSpeaker`.
  /// `.videoChat` defaults to the loudspeaker while keeping the same echo
  /// cancellation. `.mixWithOthers` keeps other apps' music playing (lowered
  /// while a voice plays, see `buildGraph`).
  ///
  /// Routes `.earpiece` et `.loudspeaker` : `.voiceChat`, un appel. Le
  /// haut-parleur y est une sortie forcée (`overrideOutputAudioPort`).
  ///
  /// Configured once per session, never on the press path: reconfiguring a
  /// session while capturing stalls the microphone.
  private func configureSessionCategory() throws {
    let session = AVAudioSession.sharedInstance()
    switch route {
    case .speaker:
      var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
      // Les deux canaux autorisés, iOS prend celui d'appel : tout passe en mono.
      if bluetoothCallChannel { options.insert(.allowBluetooth) }
      try session.setCategory(.playAndRecord, mode: .videoChat, options: options)
    case .earpiece, .loudspeaker:
      try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
    }
  }

  private func configureSession() throws {
    try configureSessionCategory()
    let session = AVAudioSession.sharedInstance()
    try session.setPreferredSampleRate(sampleRate)
    try session.setPreferredIOBufferDuration(0.02)
  }

  /// Active la session et démarre le moteur. Faux si un appel tient l'audio :
  /// iOS refuse alors la session (`cannotInterruptOthers`), et ce n'est pas
  /// une panne.
  private func activate() throws -> Bool {
    if !managedSession {
      do {
        try AVAudioSession.sharedInstance().setActive(true)
      } catch {
        return false
      }
    }
    if source == nil { try buildGraph() }
    if !engine.isRunning {
      do { try engine.start() } catch { return false }
    }
    applyRoute()
    return true
  }

  /// La sortie forcée est remise à zéro par iOS à chaque changement de route
  /// (un casque branché) : elle est réappliquée par l'observateur.
  private func applyRoute() {
    let session = AVAudioSession.sharedInstance()
    let headset = session.currentRoute.outputs.contains {
      $0.portType != .builtInReceiver && $0.portType != .builtInSpeaker
    }
    try? session.overrideOutputAudioPort(route == .loudspeaker && !headset ? .speaker : .none)
    report(currentOutput())
  }

  private func currentOutput() -> String {
    guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType else { return "none" }
    switch port {
    case .builtInReceiver: return "earpiece"
    case .builtInSpeaker: return "speaker"
    case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: return "bluetooth"
    default: return "headset"
    }
  }

  private func report(_ value: String) {
    guard output != value else { return }
    output = value
    let listeners = listenersLock.withLock { Array(routeListeners.values) }
    listeners.forEach { $0(value) }
  }

  private func setPaused(_ value: Bool) {
    guard paused != value else { return }
    paused = value
    onPause?(value)
  }

  private var watchingInterruptions: Bool { pauseOnInterruption && !reserved }

  /// Réessaie toutes les deux secondes tant que l'audio est pris.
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

  /// Les notifications d'iOS, toutes ramenées sur la file du moteur.
  ///
  /// - Un appel qui arrive coupe la session : iOS arrête le moteur et ne le
  ///   relance pas. La fin d'interruption n'arrive pas toujours (app suspendue
  ///   entre-temps) : le retour au premier plan relance aussi.
  /// - iOS arrête le moteur quand la route ou le format change (casque,
  ///   Bluetooth) : il est rebranché et relancé.
  /// - La sortie forcée est réappliquée à chaque changement de route.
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

    observers.append(center.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      self?.queue.async { self?.engineConfigurationChanged() }
    })

    observers.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: nil
    ) { [weak self] note in
      // Our own override posts `.override`; reacting to it would loop.
      let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
      guard raw != AVAudioSession.RouteChangeReason.override.rawValue else { return }
      self?.queue.async {
        guard let self, self.listening, !self.paused else { return }
        self.applyRoute()
      }
    })
  }

  private func interrupted(_ type: AVAudioSession.InterruptionType) {
    guard listening, watchingInterruptions else { return }
    switch type {
    case .began:
      // Le micro se referme : une émission en cours s'arrête là.
      stopTransmittingNow()
      setPaused(true)
      scheduleResume()
    case .ended:
      resume()
    @unknown default:
      break
    }
  }

  private func engineConfigurationChanged() {
    guard listening, !paused else { return }
    if let node = sink {
      engine.detach(node)
      sink = nil
    }
    if transmitting { try? attachMicrophone() }
    try? engine.start()
  }

  // MARK: - Réception

  /// Ouvre la réception : un flux à la fois (`voices` = 0), ou jusqu'à
  /// `voices` (1 à 16) entendus ensemble, mélangés. Rend vrai si elle démarre
  /// en pause, un appel tenant l'audio : elle reprendra seule.
  ///
  /// `managedSession` : la session appartient à l'app (CallKit), qui l'a déjà
  /// activée et la désactivera.
  @discardableResult
  public func startListening(targetMs: UInt32, maxMs: UInt32, voices: Int = 0, managedSession: Bool = false) throws -> Bool {
    try onQueue {
      guard !listening else { return paused }
      self.managedSession = managedSession
      reservoirLength = 0
      reservoirRead = 0

      let code = lock.withLock {
        voices > 0 ? goul_mix_open(UInt32(voices), targetMs, maxMs) : goul_recv_open(targetMs, maxMs)
      }
      guard code == GOUL_OK else {
        throw GoulAudioError.core(voices > 0 ? "goul_mix_open" : "goul_recv_open", code)
      }
      self.voices = voices

      do {
        try configureSession()
      } catch {
        closeReceiver()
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

  private func enableVoiceProcessing() {
    try? engine.inputNode.setVoiceProcessingEnabled(true)
  }

  /// Le graphe de lecture, monté une fois par session.
  private func buildGraph() throws {
    // Enabled before the engine starts, and never afterwards: turning voice
    // processing on swaps the input node's audio unit and changes its format,
    // and AVAudioEngine answers a format mismatch with an assertion.
    enableVoiceProcessing()

    // Route `.speaker` (la musique des autres apps continue) : le traitement
    // de la voix ne la baisse que quand une voix passe, et au minimum.
    if route == .speaker, #available(iOS 17.0, *) {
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
    let mixing = voices > 0

    var written = 0
    while written < frameCount {
      if reservoirRead >= reservoirLength {
        // Copied out under the lock: the PCM scratch buffer is shared with the
        // encoder, which could overwrite it the moment the lock is released.
        let samples = lock.withLock { () -> Int in
          let pcm = goul_pcm_buffer()
          let n = Int(mixing
            ? goul_mix_pull(pcm, size_t(frameSamples))
            : goul_recv_pull(pcm, size_t(frameSamples)))
          if n > 0, let pcm {
            for i in 0..<n { reservoir[i] = Float(pcm[i]) / 32768.0 }
          }
          return n
        }

        // Silence rather than nothing: the buffer is filling, or the
        // transmission is over.
        guard samples > 0 else { break }
        reservoirLength = samples
        reservoirRead = 0
      }

      let take = min(reservoirLength - reservoirRead, frameCount - written)
      (out + written).update(from: reservoir + reservoirRead, count: take)
      reservoirRead += take
      written += take
    }

    if written < frameCount {
      for i in written..<frameCount { out[i] = 0 }
    }
    return noErr
  }

  /// Remet une trame reçue au tampon de lecture, ou au mélange.
  public func receive(_ frame: Data) {
    // En pause, rien ne joue : ce qui arrive serait entendu en retard.
    guard listening, !paused else { return }
    let mixing = voices > 0
    lock.withLock {
      let capacity = Int(goul_frame_buffer_cap())
      guard frame.count <= capacity, let destination = goul_frame_buffer() else { return }
      frame.copyBytes(to: destination, count: frame.count)
      if mixing {
        _ = goul_mix_push(destination, size_t(frame.count))
      } else {
        _ = goul_recv_push(destination, size_t(frame.count))
      }
    }
  }

  /// La transmission est finie ; ce qui reste joue jusqu'au bout. En mélange,
  /// `streamId` dit laquelle (nil : toutes).
  public func endStream(streamId: UInt32? = nil) {
    guard listening else { return }
    let mixing = voices > 0
    lock.withLock {
      if !mixing {
        goul_recv_end_stream()
      } else if let streamId {
        goul_mix_end_stream(streamId)
      } else {
        goul_mix_end_all()
      }
    }
  }

  /// En mélange : les flux entendus dans la dernière trame jouée.
  public func speakers() -> [UInt32] {
    guard listening, voices > 0 else { return [] }
    return lock.withLock {
      guard let out = goul_stats_buffer() else { return [] }
      let n = Int(goul_mix_speakers(out, 16))
      return n > 0 ? (0..<n).map { out[$0] } : []
    }
  }

  /// received, played, droppedLate, droppedFull, underruns, concealed.
  public func stats() -> [UInt32] {
    let zero = [UInt32](repeating: 0, count: 6)
    guard listening else { return zero }
    let mixing = voices > 0
    return lock.withLock {
      guard let out = goul_stats_buffer() else { return zero }
      let n = mixing ? goul_mix_stats(out, 6) : goul_recv_stats(out, 6)
      return n == 6 ? (0..<6).map { out[$0] } : zero
    }
  }

  public func stopListening() {
    onQueue { stopListeningNow() }
  }

  private func closeReceiver() {
    let mixing = voices > 0
    lock.withLock {
      if mixing { goul_mix_close() } else { goul_recv_close() }
    }
    voices = 0
  }

  private func stopListeningNow() {
    guard listening else { return }
    listening = false
    paused = false

    resumeWork?.cancel()
    resumeWork = nil
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()

    try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)

    engine.stop()
    if let node = source {
      engine.detach(node)
      source = nil
    }
    if let node = sink {
      engine.detach(node)
      sink = nil
    }

    closeReceiver()
    // Le moteur est arrêté : le rendu ne tourne plus, rien ne lit ce reste.
    reservoirLength = 0
    reservoirRead = 0

    if !managedSession {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    managedSession = false
    report("none")
  }

  // MARK: - Émission

  /// Ouvre le micro et produit des trames (`onFrame`). Rend vrai si la sortie
  /// a dû s'ouvrir pour l'occasion — jamais sur iOS, où la session reste
  /// ouverte toute l'écoute. Refuse (`AudioBusyException`) pendant l'appel
  /// d'une autre app.
  @discardableResult
  public func startTransmitting(streamId: UInt32, bitrate: Int32) throws -> Bool {
    try onQueue {
      try startTransmittingNow(streamId: streamId, bitrate: bitrate)
      return false
    }
  }

  private func startTransmittingNow(streamId: UInt32, bitrate: Int32) throws {
    guard !transmitting else { return }
    // Un appel tient l'audio : pas de micro.
    if watchingInterruptions, paused { throw AudioBusyException() }

    let code = lock.withLock { goul_send_open(streamId, bitrate) }
    guard code == GOUL_OK else {
      throw GoulAudioError.core("goul_send_open", code)
    }

    do {
      try attachMicrophone()
    } catch {
      lock.withLock { goul_send_close() }
      throw error
    }
    captureQueue.sync { pending.removeAll(keepingCapacity: true) }
    transmitting = true

    if !engine.isRunning {
      do {
        try engine.start()
      } catch {
        // L'interruption n'est pas encore notifiée, mais l'appel est là.
        stopTransmittingNow()
        if watchingInterruptions { throw AudioBusyException() }
        throw error
      }
    }
  }

  /// Le micro, par un `AVAudioSinkNode` : il reçoit chaque tampon matériel
  /// (~20 ms), là où un tap d'`AVAudioEngine` livre par blocs de ~100 ms
  /// quelle que soit la taille demandée. Avec un tap, la voix partait par
  /// rafales de cinq trames, et le tampon de lecture d'en face se vidait entre
  /// deux : la voix arrivait hachée.
  ///
  /// Branché une fois et laissé en place jusqu'à la fin de l'écoute : couper
  /// le micro ne fait que lever `transmitting`, sans redémarrer le moteur —
  /// donc sans trou dans ce qu'on entend.
  private func attachMicrophone() throws {
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)

    // A sample rate of zero means the input is not really there — almost
    // always a microphone permission that was never granted.
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw GoulAudioError.noInput
    }
    guard
      let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
      let converter = AVAudioConverter(from: format, to: target)
    else {
      throw GoulAudioError.format
    }
    captureQueue.sync {
      self.converter = converter
      self.target = target
    }
    guard sink == nil else { return }

    let node = AVAudioSinkNode { [weak self] _, frameCount, list -> OSStatus in
      guard let self, self.transmitting,
            let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
      else { return noErr }
      copy.frameLength = frameCount
      let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
      let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
      for i in 0..<min(src.count, dst.count) {
        guard let from = src[i].mData, let to = dst[i].mData else { continue }
        memcpy(to, from, Int(min(src[i].mDataByteSize, dst[i].mDataByteSize)))
      }
      // Conversion et encodage hors du fil audio.
      self.captureQueue.async { self.capture(copy) }
      return noErr
    }

    // Brancher un nœud demande un moteur à l'arrêt : une fois par écoute.
    let running = engine.isRunning
    if running { engine.stop() }
    engine.attach(node)
    engine.connect(input, to: node, format: format)
    sink = node
    if running { try engine.start() }
  }

  /// Sur `captureQueue` : convertit en 48 kHz mono, découpe en trames de
  /// 20 ms, encode, et livre chaque trame.
  private func capture(_ buffer: AVAudioPCMBuffer) {
    guard transmitting, let converter, let target else { return }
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
      if let frame { onFrame?(frame) }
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

  public func stopTransmitting() {
    onQueue { stopTransmittingNow() }
  }

  private func stopTransmittingNow() {
    guard transmitting else { return }
    transmitting = false
    // Après les trames déjà en route vers l'encodeur.
    captureQueue.sync {
      pending.removeAll(keepingCapacity: true)
      lock.withLock { goul_send_close() }
    }
    // Micro ouvert sans écoute (un vocal qu'on enregistre) : le moteur n'a
    // plus de raison de tourner, ni le micro de rester branché (le point
    // orange d'iOS).
    if !listening {
      engine.stop()
      if let node = sink {
        engine.detach(node)
        sink = nil
      }
    }
  }

  /// Sur iOS, la sortie est prête dès que la session l'est.
  public func awaitOutputReady(timeoutMs: Int, ready: @escaping () -> Void) {
    DispatchQueue.main.async(execute: ready)
  }

  public func release() {
    onQueue {
      stopTransmittingNow()
      stopListeningNow()
    }
  }
}

/// Un appel d'une autre app tient l'audio. Reconnu à son code, pas à son texte.
public final class AudioBusyException: Exception, @unchecked Sendable {
  override public var code: String { "ERR_AUDIO_BUSY" }
  override public var reason: String { "L’audio est pris par un appel." }
}

public enum GoulAudioError: Error, LocalizedError {
  case core(String, Int32)
  case format
  case noInput

  public var errorDescription: String? {
    switch self {
    case let .core(name, code): return "\(name) : \(code)"
    case .format: return "Format audio indisponible."
    case .noInput: return "Micro indisponible. Vérifiez l’autorisation dans les réglages."
    }
  }
}

private extension NSLock {
  func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}
