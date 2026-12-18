package expo.modules.goulaudio

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.ShortBuffer

/**
 * Le cœur audio, tel que Kotlin le voit.
 *
 * Everything below is implemented in github.com/raucheacho/goul — the same Zig
 * source the dispatch console runs as WebAssembly. The codec settings, the
 * frame format and the play-out buffer are not reimplemented here, which is
 * the whole point: a rider and a dispatcher cannot disagree about how a stream
 * decodes if there is only one implementation of it.
 *
 * Nothing is copied across JNI. [pcm] and [frame] are direct buffers over the
 * module's own scratch memory, so the microphone is written straight into the
 * encoder's input and frames are read straight out of its output. That is why
 * [sendPush] and [recvPull] take no arguments.
 *
 * **One call at a time.** The buffers are shared, so capture and playback must
 * not touch them concurrently — [AudioEngine] gives each its own thread and
 * keeps them off each other's calls.
 */
internal object GoulAudioNative {
  init {
    System.loadLibrary("goul-audio")
  }

  /** 20 ms of audio, as samples. */
  val frameSamples: Int by lazy { frameSamples() }

  /** 48 kHz — what the codec runs at. */
  val sampleRate: Int by lazy { sampleRate() }

  /** Microphone in, decoded audio out. Little-endian, as ARM and x86 are. */
  val pcm: ShortBuffer by lazy {
    pcmBuffer().order(ByteOrder.nativeOrder()).asShortBuffer()
  }

  /** Encoded frames, both directions. */
  val frame: ByteBuffer by lazy {
    frameBuffer().order(ByteOrder.nativeOrder())
  }

  private external fun pcmBuffer(): ByteBuffer
  private external fun frameBuffer(): ByteBuffer
  private external fun frameSamples(): Int
  private external fun sampleRate(): Int

  /** @param streamId identifies one press of the button. */
  external fun sendOpen(streamId: Int, bitrate: Int): Int

  /** Encodes [pcm] into [frame]. Returns the byte count, or a negative code. */
  external fun sendPush(): Int

  external fun sendClose()

  external fun recvOpen(targetMs: Int, maxMs: Int): Int

  /** Hands the first [length] bytes of [frame] to the play-out buffer. */
  external fun recvPush(length: Int): Int

  /** Writes the next 20 ms into [pcm]. Returns samples, or 0 for silence. */
  external fun recvPull(): Int

  external fun recvEndStream()

  external fun recvClose()

  /** received, played, droppedLate, droppedFull, underruns, concealed. */
  external fun recvStats(out: IntArray): Int

  // Plusieurs voix entendues ensemble, mélangées (voir goul_mix_* dans le cœur).

  /** Up to [voices] streams at once, 1 to 16. */
  external fun mixOpen(voices: Int, targetMs: Int, maxMs: Int): Int

  /** Hands the first [length] bytes of [frame] to the mix. */
  external fun mixPush(length: Int): Int

  /** Writes the next 20 ms of every voice, summed, into [pcm]. */
  external fun mixPull(): Int

  external fun mixEndStream(streamId: Int)

  external fun mixEndAll()

  /** Stream ids heard in the last pull (their bits). Returns how many. */
  external fun mixSpeakers(out: IntArray): Int

  external fun mixStats(out: IntArray): Int

  external fun mixClose()
}
