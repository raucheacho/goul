package expo.modules.goulaudio

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.ToneGenerator
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Le moteur audio de goul sur Android : le micro et le haut-parleur, autour du
 * cœur.
 *
 * Bas niveau, sans métier. Il sait capter le micro en trames, jouer une voix
 * ou en mélanger plusieurs, choisir une sortie, tenir la sortie seulement
 * pendant l'activité, et signaler ce qui arrive (un appel d'une autre app, un
 * changement de sortie). *Quand* s'en servir — un talkie, un appel, un vocal,
 * un salon audio — est l'affaire de l'app qui l'utilise.
 *
 * Un seul moteur par app ([shared]) : le cœur n'a qu'un état d'émission et
 * qu'un état de réception par sens. Il s'utilise du JavaScript (module
 * GoulAudio) comme du code natif d'une app (un moteur d'appel qui doit tenir
 * sans JavaScript, écran verrouillé) ; [reserved] dit qu'un propriétaire natif
 * le tient.
 *
 * One thread each for capture and playback, and they never share a call into
 * [GoulAudioNative] at the same time — the scratch buffers behind it are
 * single-occupancy.
 *
 * The voice processing — echo cancellation, noise suppression, gain control —
 * is the platform's. `VOICE_COMMUNICATION` asks the OS for its tuned capture
 * path, and the three effects below are attached on top where the device
 * offers them.
 */
class AudioEngine private constructor(private val context: Context) {

  companion object {
    /** Four frames of slack absorb a scheduling hiccup without audible delay. */
    private const val BUFFER_FRAMES = 4

    private const val TAG = "GoulAudio"

    /** Le rythme des vérifications « un appel est-il en cours ? ». */
    private const val CALL_CHECK_MS = 2_000L

    /** [awaitOutputReady] : relecture de l'état du canal d'appel du casque. */
    private const val SCO_POLL_MS = 50L

    /** Le casque ouvre sa voie audio juste après le lien : un court délai. */
    private const val SCO_SETTLE_MS = 150L

    @Volatile private var instance: AudioEngine? = null

    /** Le moteur de l'app, créé au premier appel. */
    @JvmStatic
    fun shared(context: Context): AudioEngine =
      instance ?: synchronized(this) {
        instance ?: AudioEngine(context.applicationContext).also { instance = it }
      }
  }

  /**
   * Où va la voix. Un casque ou des écouteurs branchés passent toujours avant
   * le haut-parleur et l'écouteur.
   */
  enum class Route {
    /** Casque, sinon le haut-parleur ; jamais l'écouteur. */
    SPEAKER,

    /** Casque, sinon l'écouteur, comme un appel téléphonique. */
    EARPIECE,

    /** Casque, sinon le haut-parleur : le bouton « haut-parleur » d'un appel. */
    LOUDSPEAKER,
  }

  // ── Ce que l'app branche ──────────────────────────────────────────────────

  /** Chaque trame encodée pendant l'émission, prête pour le réseau. */
  @Volatile var onFrame: ((ByteArray) -> Unit)? = null

  /** Vrai : un appel d'une autre app tient l'audio, tout est en pause.
   *  Faux : l'audio est rendu, la réception a repris. */
  @Volatile var onPause: ((Boolean) -> Unit)? = null

  /**
   * Un propriétaire natif tient le moteur (le moteur d'appel d'une app) : le
   * module JavaScript n'y touche plus, et les appels des autres apps sont son
   * affaire, pas celle du moteur.
   */
  @Volatile var reserved = false

  private val routeListeners = CopyOnWriteArrayList<(String) -> Unit>()

  /**
   * La sortie effective à chaque changement : `speaker`, `earpiece`,
   * `headset`, `bluetooth`, ou `none` quand la sortie est rendue. De quoi
   * éteindre l'écran contre la joue, par exemple : c'est à l'app de le faire.
   */
  fun addRouteListener(listener: (String) -> Unit) {
    routeListeners.add(listener)
  }

  fun removeRouteListener(listener: (String) -> Unit) {
    routeListeners.remove(listener)
  }

  /** La dernière sortie signalée. */
  @Volatile var output: String = "none"
    private set

  val isListening: Boolean get() = listening
  val isPlaying: Boolean get() = playing.get()
  val isTransmitting: Boolean get() = capturing.get()
  val isPaused: Boolean get() = paused

  // ── L'état ────────────────────────────────────────────────────────────────

  private val capturing = AtomicBoolean(false)
  private val playing = AtomicBoolean(false)

  private var record: AudioRecord? = null
  private var track: AudioTrack? = null
  private var effects = mutableListOf<android.media.audiofx.AudioEffect>()

  /** Le gain logiciel, quand l'appareil n'a pas d'AGC (voir [SoftGain]). */
  @Volatile private var softGain: SoftGain? = null

  private var captureThread: Thread? = null
  private var playbackThread: Thread? = null

  private val audio by lazy { context.getSystemService(Context.AUDIO_SERVICE) as AudioManager }

  /** True while we hold a Bluetooth SCO link open — API < 31 only. */
  private var scoStarted = false

  /** La sortie choisie est un casque Bluetooth (API ≥ 31). */
  @Volatile private var routedBluetooth = false

  @Volatile private var route = Route.SPEAKER

  /** La réception est ouverte : jouée, ou en pause pendant un appel. */
  @Volatile private var listening = false

  /** Plusieurs voix mélangées (le nombre), ou 0 pour un seul flux à la fois. */
  @Volatile private var voices = 0

  /** Un appel d'une autre app tient l'audio : sortie et micro coupés. */
  @Volatile private var paused = false

  /** Se mettre en pause pendant l'appel d'une autre app. */
  @Volatile private var pauseOnInterruption = true

  /**
   * La sortie (mode communication, casque en SCO) n'est tenue que pendant
   * l'activité, et rendue après ce silence. 0 : tenue toute la session.
   */
  @Volatile private var releaseWhenIdleMs = 0L

  /** Dernière trame reçue ou émise, annonce comprise ([prepare]). */
  @Volatile private var lastActivity = 0L
  private val wakePending = AtomicBoolean(false)

  private val main = Handler(Looper.getMainLooper())

  // ── Réglages ──────────────────────────────────────────────────────────────

  /** Choisit la sortie, en cours de session compris. */
  @Synchronized
  fun setRoute(value: Route) {
    route = value
    if (playing.get()) applyRouting()
  }

  /** Se mettre en pause, et reprendre seul, pendant l'appel d'une autre app. */
  @Synchronized
  fun setPauseOnInterruption(value: Boolean) {
    pauseOnInterruption = value
  }

  /**
   * Ne tenir la sortie que pendant l'activité : ouverte à la première trame
   * reçue, à [prepare] ou à l'émission, rendue après [ms] de silence. Avec un
   * casque Bluetooth, c'est ce qui le laisse revenir à la musique entre deux
   * échanges. 0 : la sortie est tenue toute la session.
   */
  @Synchronized
  fun setReleaseWhenIdle(ms: Long) {
    if (releaseWhenIdleMs == ms) return
    releaseWhenIdleMs = ms
    touch()
    // Repassé en sortie permanente : elle s'ouvre tout de suite.
    if (ms == 0L && listening && !paused && !playing.get()) {
      runCatching { startOutput() }.onFailure { Log.w(TAG, "sortie permanente", it) }
    }
  }

  /** Ouvre la sortie maintenant, avant qu'une voix n'arrive (sortie tenue
   *  seulement pendant l'activité). */
  fun prepare() {
    if (releaseWhenIdleMs == 0L || !listening || paused) return
    touch()
    wake()
  }

  // ── Les appels des autres apps ────────────────────────────────────────────

  /**
   * Un appel est-il en cours, chez une autre app ?
   *
   * Le téléphone passe en MODE_IN_CALL. Une app d'appel (WhatsApp, Meet…)
   * enregistre en VOICE_COMMUNICATION : sa capture se voit, anonyme, dans les
   * enregistrements actifs. La nôtre en est exclue par son identifiant.
   */
  private fun callActive(): Boolean {
    val mode = audio.mode
    if (mode == AudioManager.MODE_IN_CALL) return true
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && mode == AudioManager.MODE_CALL_SCREENING) return true

    val ours = record?.audioSessionId
    return runCatching {
      audio.activeRecordingConfigurations.any { config ->
        config.clientAudioSessionId != ours &&
          (config.clientAudioSource == MediaRecorder.AudioSource.VOICE_COMMUNICATION ||
            config.clientAudioSource == MediaRecorder.AudioSource.VOICE_CALL)
      }
    }.getOrDefault(false)
  }

  /** Android 10+ coupe en silence le micro d'une app pendant l'appel d'une autre. */
  private fun captureSilenced(): Boolean =
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
      record?.activeRecordingConfiguration?.isClientSilenced == true

  /** Les appels sont-ils à surveiller ? Pas quand un propriétaire natif s'en charge. */
  private fun watchingCalls(): Boolean = pauseOnInterruption && !reserved

  /** Revu à chaque changement d'enregistrement chez n'importe quelle app, et
   *  toutes les deux secondes pour l'appel téléphonique, qui n'en signale pas. */
  private val recordingCallback = object : AudioManager.AudioRecordingCallback() {
    override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>?) {
      checkCall()
    }
  }

  private val periodicCheck = object : Runnable {
    override fun run() {
      checkCall()
      main.postDelayed(this, CALL_CHECK_MS)
    }
  }

  @Synchronized
  private fun checkCall() {
    if (!listening) return
    if (!watchingCalls()) {
      // Plus surveillé (un propriétaire natif a pris le moteur) : une pause en
      // cours n'a plus de raison d'être.
      if (paused) resumeAfterCall()
      return
    }
    val busy = callActive() || captureSilenced()
    if (busy && !paused) {
      pauseForCall()
    } else if (!busy && paused) {
      resumeAfterCall()
    }
  }

  private fun resumeAfterCall() {
    if (releaseWhenIdleMs > 0) {
      // Rien n'est rouvert : la sortie revient avec la prochaine activité, et
      // le casque reste à la musique après l'appel.
      setPaused(false)
      return
    }
    runCatching { startOutput() }
      .onSuccess { setPaused(false) }
      .onFailure { Log.w(TAG, "reprise après l'appel", it) }
  }

  private fun pauseForCall() {
    stopCapture()
    stopOutput(duringCall = true)
    setPaused(true)
  }

  private fun setPaused(value: Boolean) {
    if (paused == value) return
    paused = value
    onPause?.invoke(value)
  }

  // ── La sortie tenue seulement pendant l'activité ──────────────────────────

  private fun touch() {
    lastActivity = SystemClock.elapsedRealtime()
  }

  /** Appelé de n'importe quel fil : le travail part sur le fil principal, une
   *  fois par réveil. */
  private fun wake() {
    if (playing.get() || !wakePending.compareAndSet(false, true)) return
    main.post {
      wakePending.set(false)
      openOutput()
    }
  }

  @Synchronized
  private fun openOutput() {
    if (!listening || paused || playing.get()) return
    if (watchingCalls() && callActive()) {
      pauseForCall()
      return
    }
    runCatching { startOutput() }.onFailure { Log.w(TAG, "ouverture de la sortie", it) }
  }

  private val idleCheck = object : Runnable {
    override fun run() {
      releaseIfIdle()
      main.postDelayed(this, 1_000L)
    }
  }

  @Synchronized
  private fun releaseIfIdle() {
    if (releaseWhenIdleMs == 0L || !playing.get() || capturing.get() || paused) return
    if (SystemClock.elapsedRealtime() - lastActivity < releaseWhenIdleMs) return
    stopOutput(duringCall = false)
  }

  /**
   * Appelle [ready] sur le fil principal quand la sortie peut porter un son
   * sans le perdre : tout de suite, sauf avec un casque Bluetooth dont le canal
   * d'appel s'établit (au plus [timeoutMs]).
   *
   * L'état est relu toutes les [SCO_POLL_MS] : la diffusion
   * ACTION_SCO_AUDIO_STATE_UPDATED n'arrive qu'à startBluetoothSco, pas à
   * setCommunicationDevice.
   */
  fun awaitOutputReady(timeoutMs: Long, ready: () -> Unit) {
    if (!routedBluetooth && !scoStarted) {
      main.post(ready)
      return
    }

    val start = SystemClock.elapsedRealtime()
    val deadline = start + timeoutMs
    main.post(object : Runnable {
      override fun run() {
        @Suppress("DEPRECATION")
        val sco = runCatching { audio.isBluetoothScoOn }.getOrDefault(false)
        when {
          sco -> {
            Log.i(TAG, "canal casque prêt après ${SystemClock.elapsedRealtime() - start} ms")
            main.postDelayed(ready, SCO_SETTLE_MS)
          }
          SystemClock.elapsedRealtime() >= deadline -> {
            Log.i(TAG, "canal casque pas prêt après $timeoutMs ms")
            ready()
          }
          else -> main.postDelayed(this, SCO_POLL_MS)
        }
      }
    })
  }

  /** Un bip court sur le canal de la voix, au volume des appels. */
  fun playTone(durationMs: Int) {
    main.post {
      runCatching {
        val tone = ToneGenerator(AudioManager.STREAM_VOICE_CALL, ToneGenerator.MAX_VOLUME)
        tone.startTone(ToneGenerator.TONE_PROP_BEEP, durationMs)
        main.postDelayed({ tone.release() }, durationMs + 180L)
      }
    }
  }

  // ── Réception ─────────────────────────────────────────────────────────────

  /**
   * Ouvre la réception : un flux à la fois ([voices] = 0), ou jusqu'à
   * [voices] (1 à 16) entendus ensemble, mélangés. Vrai si elle démarre en
   * pause, un appel d'une autre app tenant l'audio.
   */
  @Synchronized
  fun startPlayback(targetMs: Int, maxMs: Int, voices: Int = 0): Boolean {
    if (listening) return paused

    val code = synchronized(GoulAudioNative) {
      if (voices > 0) GoulAudioNative.mixOpen(voices, targetMs, maxMs)
      else GoulAudioNative.recvOpen(targetMs, maxMs)
    }
    if (code != 0) throw IllegalStateException(if (voices > 0) "mixOpen: $code" else "recvOpen: $code")

    this.voices = voices
    listening = true
    runCatching { audio.registerAudioRecordingCallback(recordingCallback, main) }
    main.postDelayed(periodicCheck, CALL_CHECK_MS)
    main.postDelayed(idleCheck, 1_000L)

    if (watchingCalls() && callActive()) {
      setPaused(true)
    } else if (releaseWhenIdleMs > 0) {
      // La sortie attend la première activité.
    } else {
      try {
        startOutput()
      } catch (error: Throwable) {
        stopPlayback()
        throw error
      }
    }
    return paused
  }

  /** La piste de lecture et le routage : ce qu'un appel met en pause. */
  private fun startOutput() {
    if (playing.get()) return

    val frameSamples = GoulAudioNative.frameSamples
    val minimum = AudioTrack.getMinBufferSize(
      GoulAudioNative.sampleRate,
      AudioFormat.CHANNEL_OUT_MONO,
      AudioFormat.ENCODING_PCM_16BIT
    )
    val bufferBytes = maxOf(minimum, frameSamples * 2 * BUFFER_FRAMES)

    val instance = AudioTrack.Builder()
      .setAudioAttributes(
        AudioAttributes.Builder()
          // VOICE_COMMUNICATION rather than MEDIA: it routes as a call would,
          // follows the call volume, and ducks music instead of mixing with it.
          .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
          .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
          .build()
      )
      .setAudioFormat(
        AudioFormat.Builder()
          .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
          .setSampleRate(GoulAudioNative.sampleRate)
          .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
          .build()
      )
      .setBufferSizeInBytes(bufferBytes)
      .setTransferMode(AudioTrack.MODE_STREAM)
      .build()

    track = instance
    playing.set(true)
    applyRouting()
    // Only for the life of the output: it is what catches earbuds connected
    // once the app is already up.
    runCatching { audio.registerAudioDeviceCallback(deviceCallback, main) }
    instance.play()

    playbackThread = Thread({ playbackLoop(instance, frameSamples) }, "goul-playback").also {
      it.start()
    }
  }

  private fun playbackLoop(instance: AudioTrack, frameSamples: Int) {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)

    val out = ShortArray(frameSamples)
    val silence = ShortArray(frameSamples)
    val mixing = voices > 0

    while (playing.get()) {
      val samples = synchronized(GoulAudioNative) {
        val n = if (mixing) GoulAudioNative.mixPull() else GoulAudioNative.recvPull()
        if (n > 0) {
          GoulAudioNative.pcm.position(0)
          GoulAudioNative.pcm.get(out, 0, n)
        }
        n
      }

      // Silence is written, not skipped. AudioTrack.write is what paces this
      // loop: stop feeding it and the loop spins, and the next real frame
      // arrives late because nothing was holding the clock.
      if (samples > 0) instance.write(out, 0, samples) else instance.write(silence, 0, frameSamples)
    }
  }

  /** Remet une trame reçue au tampon de lecture, ou au mélange. */
  fun receive(frame: ByteArray) {
    if (releaseWhenIdleMs > 0) {
      // Mise en tampon même sortie fermée : elle s'ouvre, et le tampon garde
      // le début de la phrase le temps que le casque bascule.
      if (!listening || paused) return
      touch()
      wake()
    } else if (!playing.get()) {
      return
    }
    synchronized(GoulAudioNative) {
      GoulAudioNative.frame.position(0)
      GoulAudioNative.frame.put(frame)
      if (voices > 0) GoulAudioNative.mixPush(frame.size) else GoulAudioNative.recvPush(frame.size)
    }
  }

  /**
   * La transmission est finie ; ce qui reste joue jusqu'au bout. En mélange,
   * [streamId] dit laquelle (null : toutes).
   */
  fun endStream(streamId: Int? = null) {
    if (!listening) return
    synchronized(GoulAudioNative) {
      when {
        voices == 0 -> GoulAudioNative.recvEndStream()
        streamId == null -> GoulAudioNative.mixEndAll()
        else -> GoulAudioNative.mixEndStream(streamId)
      }
    }
  }

  /** En mélange : les flux entendus dans la dernière trame jouée (leurs bits). */
  fun speakers(): IntArray {
    if (!listening || voices == 0) return IntArray(0)
    val out = IntArray(16)
    val n = synchronized(GoulAudioNative) { GoulAudioNative.mixSpeakers(out) }
    return if (n > 0) out.copyOf(n) else IntArray(0)
  }

  /** received, played, droppedLate, droppedFull, underruns, concealed. */
  fun stats(): IntArray {
    val out = IntArray(6)
    if (!listening) return out
    synchronized(GoulAudioNative) {
      if (voices > 0) GoulAudioNative.mixStats(out) else GoulAudioNative.recvStats(out)
    }
    return out
  }

  /** Coupe la piste et rend le routage, sans toucher à l'appel d'une autre app. */
  private fun stopOutput(duringCall: Boolean) {
    if (!playing.getAndSet(false)) return

    runCatching { audio.unregisterAudioDeviceCallback(deviceCallback) }

    playbackThread?.join(500)
    playbackThread = null

    track?.run { stop(); release() }
    track = null

    restoreRouting(duringCall)
  }

  @Synchronized
  fun stopPlayback() {
    if (!listening) return
    listening = false
    paused = false

    main.removeCallbacks(periodicCheck)
    main.removeCallbacks(idleCheck)
    runCatching { audio.unregisterAudioRecordingCallback(recordingCallback) }

    val duringCall = callActive()
    stopOutput(duringCall)
    // En pause, la sortie était déjà fermée : un reste éventuel est rendu.
    restoreRouting(duringCall)

    synchronized(GoulAudioNative) {
      if (voices > 0) GoulAudioNative.mixClose() else GoulAudioNative.recvClose()
    }
    voices = 0
  }

  // ── Le routage ────────────────────────────────────────────────────────────

  /**
   * Choisit la sortie selon [route].
   *
   * It is a *preference list* rather than a single "pick this device" rule,
   * because that rule silently failed for Bluetooth — see [outputPreference].
   */
  private fun applyRouting() {
    runCatching {
      // Voice goes out over SCO/HFP, not A2DP, and that only exists in
      // communication mode. Set before selecting: on some devices the mode
      // change resets the current selection.
      audio.mode = AudioManager.MODE_IN_COMMUNICATION

      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        routeModern()
      } else {
        routeLegacy()
      }
    }
  }

  /**
   * The output we want, best first.
   *
   * Bluetooth is listed explicitly because, with a headset connected over A2DP
   * only, `communicationDevice` still reports the earpiece; without
   * BLUETOOTH_CONNECT selecting it silently fails, which is why every
   * candidate's return value is checked and the next one tried.
   */
  private fun outputPreference(route: Route) = buildList {
    // Un casque passe toujours devant, LOUDSPEAKER compris (comme sur iOS) :
    // celui qui l'a branché veut l'entendre dedans.
    add(AudioDeviceInfo.TYPE_BLUETOOTH_SCO)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) add(AudioDeviceInfo.TYPE_BLE_HEADSET)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) add(AudioDeviceInfo.TYPE_HEARING_AID)
    add(AudioDeviceInfo.TYPE_USB_HEADSET)
    add(AudioDeviceInfo.TYPE_WIRED_HEADSET)
    add(AudioDeviceInfo.TYPE_WIRED_HEADPHONES)
    // EARPIECE : l'écouteur avant le haut-parleur, comme un appel normal.
    // SPEAKER et LOUDSPEAKER : jamais l'écouteur.
    if (route == Route.EARPIECE) add(AudioDeviceInfo.TYPE_BUILTIN_EARPIECE)
    add(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
  }

  private fun isBluetooth(type: Int): Boolean =
    type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
      (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && type == AudioDeviceInfo.TYPE_BLE_HEADSET) ||
      (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && type == AudioDeviceInfo.TYPE_HEARING_AID)

  private fun outputName(type: Int): String = when {
    isBluetooth(type) -> "bluetooth"
    type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
    type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
    else -> "headset"
  }

  /**
   * Selecting a Bluetooth device needs BLUETOOTH_CONNECT since Android 12.
   *
   * Checked rather than assumed: without it `setCommunicationDevice` returns
   * false, and discarding that return is how a routing failure became an
   * inaudible app instead of an error.
   */
  private fun mayUseBluetooth(): Boolean =
    Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
      ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT) ==
      PackageManager.PERMISSION_GRANTED

  @androidx.annotation.RequiresApi(Build.VERSION_CODES.S)
  private fun routeModern() {
    routedBluetooth = false
    val available = audio.availableCommunicationDevices
    val allowBluetooth = mayUseBluetooth()

    if (!allowBluetooth) {
      Log.w(TAG, "BLUETOOTH_CONNECT refusée : sortie casque Bluetooth indisponible")
    }

    // Walk the preference list and take the first one that actually selects.
    for (type in outputPreference(route)) {
      if (isBluetooth(type) && !allowBluetooth) continue
      val device = available.firstOrNull { it.type == type } ?: continue
      if (audio.setCommunicationDevice(device)) {
        routedBluetooth = isBluetooth(type)
        Log.i(TAG, "sortie audio : ${describe(type)}")
        report(outputName(type))
        return
      }
      Log.w(TAG, "sortie refusée par le système : ${describe(type)}")
    }

    Log.e(
      TAG,
      "aucune sortie sélectionnée — disponibles : " +
        available.joinToString { describe(it.type) }
    )
    audio.communicationDevice?.let { report(outputName(it.type)) }
  }

  private fun describe(type: Int): String = when (type) {
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "Bluetooth SCO"
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "haut-parleur"
    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "écouteur"
    AudioDeviceInfo.TYPE_WIRED_HEADSET -> "casque filaire"
    AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "écouteurs filaires"
    AudioDeviceInfo.TYPE_USB_HEADSET -> "casque USB"
    else -> when {
      Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
        type == AudioDeviceInfo.TYPE_BLE_HEADSET -> "casque BLE"
      Build.VERSION.SDK_INT >= Build.VERSION_CODES.P &&
        type == AudioDeviceInfo.TYPE_HEARING_AID -> "aide auditive"
      else -> "type $type"
    }
  }

  @Suppress("DEPRECATION")
  private fun routeLegacy() {
    val hasBluetooth = mayUseBluetooth() &&
      audio.isBluetoothScoAvailableOffCall &&
      audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        .any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }

    if (hasBluetooth) {
      // SCO is not implicit: without these two calls the headset stays on A2DP,
      // which carries no microphone — the phone's own mic would be picked up.
      audio.startBluetoothSco()
      audio.isBluetoothScoOn = true
      scoStarted = true
      audio.isSpeakerphoneOn = false
      report("bluetooth")
      return
    }

    val wired = audio.isWiredHeadsetOn
    if (route != Route.EARPIECE) {
      // A wired headset is already the route in communication mode; forcing
      // the speaker would take it away from someone who chose it.
      audio.isSpeakerphoneOn = !wired
      report(if (wired) "headset" else "speaker")
    } else {
      // L'écouteur, ou le casque filaire : la route par défaut du mode
      // communication.
      audio.isSpeakerphoneOn = false
      report(if (wired) "headset" else "earpiece")
    }
  }

  private fun report(value: String) {
    if (output == value) return
    output = value
    routeListeners.forEach { runCatching { it(value) } }
  }

  /** Re-routes when a headset arrives or leaves mid-session. */
  private val deviceCallback = object : AudioDeviceCallback() {
    override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>?) {
      if (playing.get()) applyRouting()
    }

    override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>?) {
      if (playing.get()) applyRouting()
    }
  }

  /**
   * Rend tout ce que l'app a demandé.
   *
   * Le mode est une demande par app : MODE_NORMAL retire la nôtre, et le
   * téléphone suit alors celle d'un appel en cours s'il y en a un. Remettre
   * « le mode d'avant » la gardait au contraire : lu pendant l'appel d'une
   * autre app, c'était MODE_IN_COMMUNICATION, tenu ensuite pour toujours,
   * casque coincé sur son canal d'appel.
   *
   * Pendant l'appel d'une autre app, le haut-parleur (avant Android 12) est le
   * sien : il n'est pas touché.
   */
  private fun restoreRouting(duringCall: Boolean = false) {
    runCatching {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        audio.clearCommunicationDevice()
      } else if (!duringCall) {
        @Suppress("DEPRECATION")
        audio.isSpeakerphoneOn = false
      }

      if (scoStarted) {
        @Suppress("DEPRECATION")
        audio.isBluetoothScoOn = false
        @Suppress("DEPRECATION")
        audio.stopBluetoothSco()
        scoStarted = false
      }

      audio.mode = AudioManager.MODE_NORMAL
      routedBluetooth = false
    }
    report("none")
  }

  // ── Émission ──────────────────────────────────────────────────────────────

  /**
   * Ouvre le micro et produit des trames ([onFrame]). Vrai si la sortie a dû
   * s'ouvrir pour l'occasion (sortie tenue seulement pendant l'activité) : de
   * quoi attendre le casque ([awaitOutputReady]) avant un bip, par exemple.
   *
   * Refuse ([AudioBusyException]) si un appel d'une autre app tient l'audio.
   */
  @Synchronized
  fun startCapture(streamId: Int, bitrate: Int): Boolean {
    if (capturing.get()) return false

    if (watchingCalls()) {
      if (paused) throw AudioBusyException()
      if (callActive()) {
        pauseForCall()
        throw AudioBusyException()
      }
    }

    // Le micro du casque n'existe qu'en SCO, ouvert avec la sortie.
    var opened = false
    if (releaseWhenIdleMs > 0 && listening) {
      touch()
      if (!playing.get()) {
        startOutput()
        opened = true
      }
    }

    val code = synchronized(GoulAudioNative) { GoulAudioNative.sendOpen(streamId, bitrate) }
    if (code != 0) throw IllegalStateException("sendOpen: $code")

    val frameSamples = GoulAudioNative.frameSamples
    val minimum = AudioRecord.getMinBufferSize(
      GoulAudioNative.sampleRate,
      AudioFormat.CHANNEL_IN_MONO,
      AudioFormat.ENCODING_PCM_16BIT
    )
    val bufferBytes = maxOf(minimum, frameSamples * 2 * BUFFER_FRAMES)

    // La voie « appel » de la plateforme : réglée pour la voix, avec son
    // annulation d'écho et son AGC. Une exception : sans sortie ouverte (un
    // vocal) sur un appareil sans AGC. Rien ne joue, il n'y a pas d'écho, et
    // cette voie y réduit au silence la voix captée à distance (Samsung) : le
    // micro brut, et notre gain.
    val source = if (playing.get() || AutomaticGainControl.isAvailable()) MediaRecorder.AudioSource.VOICE_COMMUNICATION
      else MediaRecorder.AudioSource.MIC
    val instance = AudioRecord(
      source,
      GoulAudioNative.sampleRate,
      AudioFormat.CHANNEL_IN_MONO,
      AudioFormat.ENCODING_PCM_16BIT,
      bufferBytes
    )

    if (instance.state != AudioRecord.STATE_INITIALIZED) {
      instance.release()
      synchronized(GoulAudioNative) { GoulAudioNative.sendClose() }
      throw IllegalStateException("Le micro n’a pas pu être ouvert.")
    }

    attachEffects(instance.audioSessionId)

    // Sans sortie ouverte (un vocal, sans écoute), le canal d'appel d'un casque
    // Bluetooth n'est pas établi : son micro ne donnerait que du silence. Le
    // micro du téléphone, explicitement. Avec la sortie, le micro suit la route.
    if (!playing.get()) {
      audio.getDevices(AudioManager.GET_DEVICES_INPUTS)
        .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
        ?.let { runCatching { instance.setPreferredDevice(it) } }
    }

    record = instance
    instance.startRecording()
    capturing.set(true)

    captureThread = Thread({ captureLoop(instance, frameSamples) }, "goul-capture").also {
      it.start()
    }

    // Ouvert, mais réduit au silence par l'appel d'une autre app.
    if (watchingCalls() && captureSilenced()) {
      pauseForCall()
      throw AudioBusyException()
    }

    return opened
  }

  /**
   * The platform's own DSP, where the device provides it. A failure here is
   * not fatal: worse audio beats no audio.
   */
  private fun attachEffects(sessionId: Int) {
    runCatching {
      if (AcousticEchoCanceler.isAvailable()) {
        AcousticEchoCanceler.create(sessionId)?.also { it.enabled = true; effects.add(it) }
      }
      if (NoiseSuppressor.isAvailable()) {
        NoiseSuppressor.create(sessionId)?.also { it.enabled = true; effects.add(it) }
      }
      if (AutomaticGainControl.isAvailable()) {
        AutomaticGainControl.create(sessionId)?.also { it.enabled = true; effects.add(it) }
      }
    }
    softGain = if (effects.any { it is AutomaticGainControl }) null else SoftGain()
  }

  private fun captureLoop(instance: AudioRecord, frameSamples: Int) {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)

    val pending = ShortArray(frameSamples)
    var filled = 0

    while (capturing.get()) {
      // A short read is normal; the remainder is carried to the next pass
      // rather than padded with silence.
      val read = instance.read(pending, filled, frameSamples - filled)
      if (read <= 0) continue

      filled += read
      if (filled < frameSamples) continue
      filled = 0

      softGain?.process(pending)

      val frame = synchronized(GoulAudioNative) {
        GoulAudioNative.pcm.position(0)
        GoulAudioNative.pcm.put(pending)

        val length = GoulAudioNative.sendPush()
        if (length <= 0) return@synchronized null

        ByteArray(length).also {
          GoulAudioNative.frame.position(0)
          GoulAudioNative.frame.get(it)
        }
      }

      if (frame != null) onFrame?.invoke(frame)
    }
  }

  @Synchronized
  fun stopCapture() {
    if (!capturing.getAndSet(false)) return
    // Le silence se compte depuis la fin de l'émission.
    touch()

    captureThread?.join(500)
    captureThread = null

    record?.run { stop(); release() }
    record = null

    effects.forEach { runCatching { it.release() } }
    effects.clear()

    synchronized(GoulAudioNative) { GoulAudioNative.sendClose() }
  }

  @Synchronized
  fun release() {
    stopCapture()
    stopPlayback()
  }
}

/** Un appel d'une autre app tient l'audio. Reconnu à son code, pas à son texte. */
class AudioBusyException :
  expo.modules.kotlin.exception.CodedException("ERR_AUDIO_BUSY", "L’audio est pris par un appel.", null)
