package expo.modules.goulaudio

import kotlin.math.abs

/**
 * Contrôle de gain logiciel, pour les appareils sans `AutomaticGainControl`.
 *
 * Sans lui, la voix captée sur ces appareils arrive 20 à 30 dB sous un niveau
 * normal dès qu'on ne parle pas collé au micro : un vocal s'entend à peine.
 *
 * Trame par trame (20 ms) : le gain vise des crêtes de voix vers −12 dBFS,
 * plafonné à +24 dB, en partant de +12 dB. Il baisse aussitôt quand la voix
 * monte (pas de saturation), remonte en douceur (~20 dB/s), et reste figé dans les silences
 * pour ne pas faire monter le bruit de fond. Un limiteur doux garde les
 * crêtes restantes sous la pleine échelle.
 */
internal class SoftGain {
  var gain = START_GAIN
    private set

  fun process(samples: ShortArray, count: Int = samples.size) {
    var peak = 0
    for (i in 0 until count) {
      val v = abs(samples[i].toInt())
      if (v > peak) peak = v
    }

    if (peak >= GATE) {
      val wanted = (TARGET_PEAK / peak).coerceIn(1f, MAX_GAIN)
      gain = if (wanted < gain) wanted else minOf(wanted, gain * RISE)
    }
    if (gain == 1f) return

    for (i in 0 until count) samples[i] = limit(samples[i] * gain)
  }

  private fun limit(value: Float): Short {
    val magnitude = abs(value)
    if (magnitude <= KNEE) return value.toInt().toShort()
    // Au-delà du genou, la courbe s'aplatit vers la pleine échelle sans l'atteindre.
    val over = magnitude - KNEE
    val room = FULL_SCALE - KNEE
    val shaped = KNEE + room * over / (over + room)
    return (if (value < 0) -shaped else shaped).toInt().toShort()
  }

  companion object {
    /** −12 dBFS. */
    const val TARGET_PEAK = 8200f
    /** +24 dB. */
    const val MAX_GAIN = 16f
    /** +12 dB : la voix d'un vocal est déjà audible dès les premiers mots. */
    const val START_GAIN = 4f
    /** ~0,4 dB par trame de 20 ms. */
    const val RISE = 1.05f
    /** −56 dBFS : en dessous, c'est du silence ou du bruit, le gain ne bouge pas. */
    const val GATE = 50
    const val KNEE = 24000f
    const val FULL_SCALE = 32767f
  }
}
