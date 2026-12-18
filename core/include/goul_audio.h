/*
 * L'ABI C du cœur audio de Goul.
 *
 * The implementation is Zig, in github.com/raucheacho/goul (core/), and the same source runs
 * as WebAssembly in the browser. It carries voice for calls and for
 * push-to-talk alike. This header exists so Swift and any other C caller can
 * reach it.
 *
 * Two rules the whole surface follows:
 *
 *   - Negative is a failure, zero or above is a length or a count.
 *   - One call at a time. The scratch buffers below are shared, so capture and
 *     playback must not touch them concurrently.
 */

#ifndef GOUL_AUDIO_H
#define GOUL_AUDIO_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GOUL_OK 0
#define GOUL_ERR_ARG (-1)
#define GOUL_ERR_STATE (-2)
#define GOUL_ERR_CODEC (-3)
#define GOUL_ERR_MEMORY (-4)

/* Renseignements ---------------------------------------------------------- */

/** Samples in one 20 ms frame. */
int goul_frame_samples(void);

/** 48 kHz. */
int goul_sample_rate(void);

/* Tampons d'échange ------------------------------------------------------- */

/** Microphone in before encoding, decoded audio out after goul_recv_pull. */
int16_t *goul_pcm_buffer(void);

/** Encoded frames, both directions. */
uint8_t *goul_frame_buffer(void);
int goul_frame_buffer_cap(void);

/** Sixteen uint32_t: six counters for the stats calls, or the stream ids of
 *  goul_mix_speakers. */
uint32_t *goul_stats_buffer(void);

/* Émission ---------------------------------------------------------------- */

/** @param stream_id identifies one transmission: one call, or one press of the button. */
int goul_send_open(uint32_t stream_id, int32_t bitrate);

/** Encodes one frame. Returns bytes written to `out`, or a negative code. */
int goul_send_push(const int16_t *pcm, size_t pcm_len, uint8_t *out, size_t out_cap);

void goul_send_close(void);

/* Réception --------------------------------------------------------------- */

int goul_recv_open(uint32_t target_ms, uint32_t max_ms);

/** Hands a frame off the socket to the play-out buffer. */
int goul_recv_push(const uint8_t *bytes, size_t len);

/** Writes the next 20 ms: a frame, or a gap rebuilt (FEC, concealment).
 *  Returns samples, or 0 for silence. Never blocks. */
int goul_recv_pull(int16_t *pcm, size_t pcm_cap);

/** The transmission is over; what is buffered still plays out, even below
 *  the start-up target. */
void goul_recv_end_stream(void);

void goul_recv_close(void);

/** received, played, dropped_late, dropped_full, underruns, concealed. */
int goul_recv_stats(uint32_t *out, size_t cap);

/* Plusieurs voix ---------------------------------------------------------- */
/*
 * Several transmissions heard at once (a group call, a live audio room),
 * mixed. The receiver above follows one at a time. Both can be open together.
 * Who may speak is the app's to decide: this only mixes what arrives.
 */

/** Up to `voices` streams at once (1 to 16); a stream beyond is refused. */
int goul_mix_open(uint32_t voices, uint32_t target_ms, uint32_t max_ms);

/** Hands a frame off the socket to the mix; its stream id picks the voice. */
int goul_mix_push(const uint8_t *bytes, size_t len);

/** The next 20 ms, every voice summed. Returns samples, or 0 when nobody is
 *  heard. Never blocks. */
int goul_mix_pull(int16_t *pcm, size_t pcm_cap);

/** One transmission is over; what it holds still plays out. */
void goul_mix_end_stream(uint32_t stream_id);

/** Every transmission is over. */
void goul_mix_end_all(void);

/** Stream ids heard in the last goul_mix_pull. Returns how many were written. */
int goul_mix_speakers(uint32_t *out, size_t cap);

/** The counters of every voice added up, in the order of goul_recv_stats. */
int goul_mix_stats(uint32_t *out, size_t cap);

void goul_mix_close(void);

#ifdef __cplusplus
}
#endif

#endif /* GOUL_AUDIO_H */
