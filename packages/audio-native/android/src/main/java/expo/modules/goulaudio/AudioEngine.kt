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
import android.os.Build
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import expo.modules.kotlin.exception.CodedException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Les deux fils de l'audio : le micro et le haut-parleur.
 *
 * One thread each, and they never share a call into [GoulAudioNative] — the
 * scratch buffers behind it are single-occupancy. Capture only runs while
 * transmitting; playback runs for the whole session, because a radio has to be
 * able to receive at any moment — sauf en mode « musique » ([releaseWhenIdle]),
 * où la sortie n'est tenue que pendant les échanges.
 *
 * The voice processing — echo cancellation, noise suppression, gain control —
 * is the platform's, not ours. `VOICE_COMMUNICATION` asks the OS for its
 * tuned capture path, and the three effects below are attached on top where
 * the device offers them. Writing that DSP by hand would be months of work to
 * arrive somewhere worse.
 */
internal class AudioEngine(
  private val context: Context,
  private val onFrame: (ByteArray) -> Unit,
  private val onPause: (Boolean) -> Unit,
) {

  private companion object {
    /** A press of the button lasts far longer than one buffer; four frames of
     *  slack absorbs a scheduling hiccup without adding audible delay. */
    const val BUFFER_FRAMES = 4

    const val TAG = "GoulAudio"

    /** Le rythme des vérifications « un appel est-il en cours ? ». */
    const val CALL_CHECK_MS = 2_000L

    /** Mode musique : le silence après lequel le casque revient à la musique.
     *  Assez long pour qu'une réponse enchaîne sans nouvelle bascule. */
    const val IDLE_RELEASE_MS = 10_000L

    /** Mode musique : l'attente maximale du canal d'appel du casque avant le bip. */
    const val SCO_WAIT_MS = 1_500L
    const val SCO_POLL_MS = 50L
    const val SCO_SETTLE_MS = 150L
  }

  private val capturing = AtomicBoolean(false)
  private val playing = AtomicBoolean(false)

  private var record: AudioRecord? = null
  private var track: AudioTrack? = null
  private var effects = mutableListOf<android.media.audiofx.AudioEffect>()

  private var captureThread: Thread? = null
  private var playbackThread: Thread? = null

  private val audio by lazy { context.getSystemService(Context.AUDIO_SERVICE) as AudioManager }

  /** True while we hold a Bluetooth SCO link open — API < 31 only. */
  private var scoStarted = false

  /** La sortie choisie est un casque Bluetooth (API ≥ 31). */
  @Volatile private var routedBluetooth = false

  /** La réception est ouverte : jouée, ou en pause pendant un appel. */
  private var listening = false

  /**
   * Un appel (téléphone, WhatsApp…) tient l'audio : la sortie est coupée, le
   * micro aussi, et rien ne touche au routage de l'appel. Le haut-parleur ou le
   * mode « communication » imposés ici en plein appel le dérouteraient.
   */
  @Volatile private var paused = false

  /**
   * Mode « musique pendant le talkie », au choix du livreur.
   *
   * Par défaut la sortie (mode communication, casque en SCO) est tenue toute la
   * session : le talkie est instantané, mais la musique et les vocaux passent
   * par le canal d'appel du casque, en mono et plus bas. Activé, elle n'est
   * tenue que pendant les échanges et rendue après [IDLE_RELEASE_MS] de silence.
   */
  @Volatile private var releaseWhenIdle = false

  /** Dernière trame reçue ou émise, annonce de parole comprise. */
  @Volatile private var lastActivity = 0L
  private val wakePending = AtomicBoolean(false)

  private val main = Handler(Looper.getMainLooper())

  // ── Les appels ────────────────────────────────────────────────────────────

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
    val busy = callActive() || captureSilenced()
    if (busy && !paused) {
      pauseForCall()
    } else if (!busy && paused) {
      if (releaseWhenIdle) {
        // Rien n'est rouvert : la sortie revient avec la prochaine voix, et le
        // casque reste à la musique après l'appel.
        setPaused(false)
        return
      }
      runCatching { startOutput() }
        .onSuccess { setPaused(false) }
        .onFailure { Log.w(TAG, "reprise après l'appel", it) }
    }
  }

  // ── Mode musique : la sortie le temps d'un échange ────────────────────────

  @Synchronized
  fun setReleaseWhenIdle(value: Boolean) {
    if (releaseWhenIdle == value) return
    releaseWhenIdle = value
    touch()
    // Repassé en mode instantané : la sortie redevient permanente tout de suite.
    if (!value && listening && !paused && !playing.get()) {
      runCatching { startOutput() }.onFailure { Log.w(TAG, "sortie permanente", it) }
    }
  }

  /** Une voix s'annonce : la sortie s'ouvre avant qu'elle n'arrive. */
  fun prepare() {
    if (!releaseWhenIdle || !listening || paused) return
    touch()
    wake()
  }

  private fun touch() {
    lastActivity = SystemClock.elapsedRealtime()
  }

  /** Appelé du fil JS : le travail part sur le fil principal, une fois par réveil. */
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
    if (callActive()) {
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
    if (!releaseWhenIdle || !playing.get() || capturing.get() || paused) return
    if (SystemClock.elapsedRealtime() - lastActivity < IDLE_RELEASE_MS) return
    stopOutput(duringCall = false)
  }

  /**
   * Le bip « vous pouvez parler », quand l'appui a dû ouvrir la sortie.
   *
   * Avec un casque Bluetooth, il attend que le canal d'appel soit établi (au
   * plus [SCO_WAIT_MS]) : c'est ce délai que le livreur ne doit pas remplir
   * de paroles perdues. L'état est relu toutes les [SCO_POLL_MS] : la
   * diffusion ACTION_SCO_AUDIO_STATE_UPDATED n'arrive qu'à startBluetoothSco,
   * pas à setCommunicationDevice, et le bip partait alors au bout du délai.
   */
  private fun beepWhenReady() {
    if (!routedBluetooth && !scoStarted) {
      main.post { beep() }
      return
    }

    val start = SystemClock.elapsedRealtime()
    val deadline = start + SCO_WAIT_MS
    main.post(object : Runnable {
      override fun run() {
        if (!capturing.get()) return
        @Suppress("DEPRECATION")
        val ready = runCatching { audio.isBluetoothScoOn }.getOrDefault(false)
        if (ready || SystemClock.elapsedRealtime() >= deadline) {
          Log.i(TAG, "bip : canal casque ${if (ready) "prêt" else "pas prêt"} après ${SystemClock.elapsedRealtime() - start} ms")
        }
        when {
          // Le casque ouvre sa voie audio juste après le lien : un court délai.
          ready -> main.postDelayed({ if (capturing.get()) beep() }, SCO_SETTLE_MS)
          SystemClock.elapsedRealtime() >= deadline -> beep()
          else -> main.postDelayed(this, SCO_POLL_MS)
        }
      }
    })
  }

  private fun beep() {
    runCatching {
      val tone = ToneGenerator(AudioManager.STREAM_VOICE_CALL, ToneGenerator.MAX_VOLUME)
      tone.startTone(ToneGenerator.TONE_PROP_BEEP, 120)
      main.postDelayed({ tone.release() }, 300)
    }
  }

  private fun pauseForCall() {
    stopCapture()
    stopOutput(duringCall = true)
    setPaused(true)
  }

  private fun setPaused(value: Boolean) {
    if (paused == value) return
    paused = value
    onPause(value)
  }

  // ── Réception ─────────────────────────────────────────────────────────────

  /** Ouvre la réception. Vrai si elle démarre en pause, un appel tenant l'audio. */
  @Synchronized
  fun startPlayback(targetMs: Int, maxMs: Int): Boolean {
    if (listening) return paused

    val code = GoulAudioNative.recvOpen(targetMs, maxMs)
    if (code != 0) throw IllegalStateException("recvOpen: $code")

    listening = true
    runCatching { audio.registerAudioRecordingCallback(recordingCallback, main) }
    main.postDelayed(periodicCheck, CALL_CHECK_MS)
    main.postDelayed(idleCheck, 1_000L)

    if (callActive()) {
      setPaused(true)
    } else if (releaseWhenIdle) {
      // Mode musique : la sortie attend la première voix ou le premier appui.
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
          // VOICE_COMMUNICATION rather than MEDIA: it routes to the earpiece
          // or the speaker as a call would, follows the call volume, and ducks
          // music instead of mixing with it.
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
    // Registered after the first routing pass, and only for the life of the
    // session: it is what catches earbuds connected once the app is already up.
    runCatching { audio.registerAudioDeviceCallback(deviceCallback, Handler(Looper.getMainLooper())) }
    instance.play()

    playbackThread = Thread({ playbackLoop(instance, frameSamples) }, "goul-playback").also {
      it.start()
    }
  }

  /**
   * Choisit la sortie : le casque du livreur d'abord, le haut-parleur sinon.
   *
   * `USAGE_VOICE_COMMUNICATION` gives the right volume curve and the right
   * ducking, but it also tells Android this is a phone call — and a phone call
   * goes to the earpiece. A phone in a handlebar mount has to be audible from
   * an arm's length away, so the earpiece is never a route we want here.
   *
   * The order below is what a rider expects: something they put on their head
   * wins, and the loudspeaker is the fallback. It is a *preference list* rather
   * than a "replace the earpiece" rule, because that rule silently failed for
   * Bluetooth — see [outputPreference].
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
   * Bluetooth is listed at all because it used to be missing entirely, and the
   * consequence was not "Bluetooth is ignored" but "the audio lands in the
   * earpiece": with a headset connected over A2DP only, `communicationDevice`
   * still reports the earpiece, so the old rule ("if it is the earpiece, take
   * the speaker") fired, tried to select the speaker, and — without
   * BLUETOOTH_CONNECT — silently failed, leaving the default in place.
   *
   * `TYPE_BUILTIN_EARPIECE` is deliberately absent: nobody holds a delivery
   * radio to their ear.
   */
  private val outputPreference = buildList {
    add(AudioDeviceInfo.TYPE_BLUETOOTH_SCO)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) add(AudioDeviceInfo.TYPE_BLE_HEADSET)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) add(AudioDeviceInfo.TYPE_HEARING_AID)
    add(AudioDeviceInfo.TYPE_USB_HEADSET)
    add(AudioDeviceInfo.TYPE_WIRED_HEADSET)
    add(AudioDeviceInfo.TYPE_WIRED_HEADPHONES)
    add(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
  }

  private fun isBluetooth(type: Int): Boolean =
    type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
      (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && type == AudioDeviceInfo.TYPE_BLE_HEADSET) ||
      (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && type == AudioDeviceInfo.TYPE_HEARING_AID)

  /**
   * Selecting a Bluetooth device needs BLUETOOTH_CONNECT since Android 12.
   *
   * Checked rather than assumed: without it `setCommunicationDevice` returns
   * false, and the previous code discarded that return — which is precisely how
   * a routing failure became an inaudible app instead of an error.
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
    // The return value matters: a device can be listed and still refuse, and
    // falling through to the next candidate is what keeps the speaker as a
    // floor rather than the earpiece.
    for (type in outputPreference) {
      if (isBluetooth(type) && !allowBluetooth) continue
      val device = available.firstOrNull { it.type == type } ?: continue
      if (audio.setCommunicationDevice(device)) {
        routedBluetooth = isBluetooth(type)
        Log.i(TAG, "sortie audio : ${describe(type)}")
        return
      }
      Log.w(TAG, "sortie refusée par le système : ${describe(type)}")
    }

    // Nothing took. Worth a line of its own: this is the state that used to be
    // silent, and it is the one where the rider hears the earpiece.
    Log.e(
      TAG,
      "aucune sortie sélectionnée — disponibles : " +
        available.joinToString { describe(it.type) }
    )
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
      // which carries no microphone — so the phone's own mic would be picked up
      // instead of the one next to the rider's mouth.
      audio.startBluetoothSco()
      audio.isBluetoothScoOn = true
      scoStarted = true
      audio.isSpeakerphoneOn = false
      return
    }

    // A wired headset is already the route in communication mode; forcing the
    // speaker would take it away from someone who chose it.
    audio.isSpeakerphoneOn = !audio.isWiredHeadsetOn
  }

  /**
   * Re-routes when a headset arrives or leaves mid-session.
   *
   * Routing used to be decided once, when playback started. A rider putting
   * their earbuds in after opening the app — which is the normal order — got
   * nothing, and had to restart the app to be heard.
   */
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
   * « le mode d'avant » la gardait au contraire : lu pendant un vocal ou un
   * appel WhatsApp, c'était MODE_IN_COMMUNICATION, et Livro le tenait ensuite
   * pour toujours, casque coincé sur son canal d'appel.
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
  }

  private fun playbackLoop(instance: AudioTrack, frameSamples: Int) {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)

    val out = ShortArray(frameSamples)
    val silence = ShortArray(frameSamples)

    while (playing.get()) {
      val samples = synchronized(GoulAudioNative) {
        val n = GoulAudioNative.recvPull()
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

  /** Hands an arriving frame to the play-out buffer. */
  fun receive(frame: ByteArray) {
    if (releaseWhenIdle) {
      // Mise en tampon même sortie fermée : elle s'ouvre, et le tampon garde le
      // début de la phrase le temps que le casque bascule.
      if (!listening || paused) return
      touch()
      wake()
    } else if (!playing.get()) {
      return
    }
    synchronized(GoulAudioNative) {
      GoulAudioNative.frame.position(0)
      GoulAudioNative.frame.put(frame)
      GoulAudioNative.recvPush(frame.size)
    }
  }

  fun endStream() {
    if (playing.get() || (releaseWhenIdle && listening)) {
      synchronized(GoulAudioNative) { GoulAudioNative.recvEndStream() }
    }
  }

  fun stats(): IntArray {
    val out = IntArray(6)
    synchronized(GoulAudioNative) { GoulAudioNative.recvStats(out) }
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
    // En pause, la sortie était déjà fermée : rien n'est encore demandé, mais
    // un reste éventuel est rendu quand même.
    restoreRouting(duringCall)

    synchronized(GoulAudioNative) { GoulAudioNative.recvClose() }
  }

  // ── Émission ──────────────────────────────────────────────────────────────

  @Synchronized
  fun startCapture(streamId: Int, bitrate: Int) {
    if (capturing.get()) return

    // Un appel tient l'audio : pas de micro, et le JS rend la parole.
    if (paused) throw AudioBusyException()
    if (callActive()) {
      pauseForCall()
      throw AudioBusyException()
    }

    // Mode musique : le micro du casque n'existe qu'en SCO, ouvert avec la sortie.
    var opened = false
    if (releaseWhenIdle) {
      touch()
      if (!playing.get()) {
        startOutput()
        opened = true
      }
    }

    val code = GoulAudioNative.sendOpen(streamId, bitrate)
    if (code != 0) throw IllegalStateException("sendOpen: $code")

    val frameSamples = GoulAudioNative.frameSamples
    val minimum = AudioRecord.getMinBufferSize(
      GoulAudioNative.sampleRate,
      AudioFormat.CHANNEL_IN_MONO,
      AudioFormat.ENCODING_PCM_16BIT
    )
    val bufferBytes = maxOf(minimum, frameSamples * 2 * BUFFER_FRAMES)

    val instance = AudioRecord(
      // The platform's voice capture path: tuned for speech, and the source
      // the OS attaches its own echo cancellation to.
      MediaRecorder.AudioSource.VOICE_COMMUNICATION,
      GoulAudioNative.sampleRate,
      AudioFormat.CHANNEL_IN_MONO,
      AudioFormat.ENCODING_PCM_16BIT,
      bufferBytes
    )

    if (instance.state != AudioRecord.STATE_INITIALIZED) {
      instance.release()
      GoulAudioNative.sendClose()
      throw IllegalStateException("Le micro n’a pas pu être ouvert.")
    }

    attachEffects(instance.audioSessionId)

    record = instance
    instance.startRecording()
    capturing.set(true)

    captureThread = Thread({ captureLoop(instance, frameSamples) }, "goul-capture").also {
      it.start()
    }

    // Ouvert, mais réduit au silence par l'appel d'une autre app.
    if (captureSilenced()) {
      pauseForCall()
      throw AudioBusyException()
    }

    if (opened) beepWhenReady()
  }

  /**
   * The platform's own DSP, where the device provides it. Availability varies
   * by manufacturer, which is why each is checked rather than assumed — and
   * why a failure here is not fatal: worse audio beats no audio.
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
  }

  private fun captureLoop(instance: AudioRecord, frameSamples: Int) {
    Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)

    val pending = ShortArray(frameSamples)
    var filled = 0

    while (capturing.get()) {
      // AudioRecord returns what it has; a short read is normal and the
      // remainder is carried to the next pass rather than padded with silence.
      val read = instance.read(pending, filled, frameSamples - filled)
      if (read <= 0) continue

      filled += read
      if (filled < frameSamples) continue
      filled = 0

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

      if (frame != null) onFrame(frame)
    }
  }

  @Synchronized
  fun stopCapture() {
    if (!capturing.getAndSet(false)) return
    // Le silence se compte depuis le relâchement.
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

/** Un appel tient l'audio. Le JS le reconnaît à son code, pas à son texte. */
internal class AudioBusyException :
  CodedException("ERR_AUDIO_BUSY", "L’audio est pris par un appel.", null)
