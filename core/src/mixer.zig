//! Plusieurs voix à la fois.
//!
//! The play-out buffer follows one transmission: a second one arriving means a
//! new talker, and the first is cut. That is right on a push-to-talk channel,
//! where one person holds the floor. It is wrong everywhere several people can
//! speak at once — a group call, a live audio room — where two voices
//! overlapping is the conversation, not an error.
//!
//! This is the raw capability for those cases, and nothing more: frames go
//! in, tagged with their stream id; 20 ms of mixed audio comes out, with the
//! list of the streams heard in it. *Who* may speak, raising a hand, roles —
//! all of that belongs to the app that orchestrates the room, not here.
//!
//! Each voice is a complete receiver of its own: a play-out buffer and an Opus
//! decoder. The same rule holds for each of them — late audio is dropped,
//! never played faster — so one voice on a bad network does not drag the
//! others behind it.

const std = @import("std");
const frame_mod = @import("frame.zig");
const jitter = @import("jitter.zig");
const codec = @import("codec.zig");

/// The most voices mixed at once. A live room rarely has more speakers than
/// this on stage, and each voice costs a decoder and a buffer whether it is
/// speaking or not.
pub const max_voices: u8 = 16;

pub const Config = struct {
    /// Voices that can be heard at the same time. A stream arriving when all
    /// are taken is refused rather than allowed to cut someone off.
    voices: u8 = 4,
    target_ms: u32 = 120,
    max_ms: u32 = 400,
    /// A voice that receives nothing for this long is ended — what it holds
    /// still plays — and then freed for another stream. It is what reclaims
    /// the voice of someone whose end of transmission never arrived.
    idle_ms: u32 = 2_000,
};

pub const Error = error{BadArgument} || std.mem.Allocator.Error || codec.Error;

const Voice = struct {
    buffer: jitter.Buffer,
    decoder: codec.Decoder,
    active: bool = false,
    /// Pulls since this voice last received a frame.
    quiet_pulls: u32 = 0,
};

pub const Mixer = struct {
    config: Config,
    voices: []Voice,

    /// The streams heard in the last mixed frame, for a "who is speaking"
    /// display. Ids only: what to show for them is the app's business.
    heard: [max_voices]u32 = undefined,
    heard_count: u8 = 0,

    /// Frames refused because every voice was taken.
    refused: u32 = 0,

    scratch: [codec.frame_size]i16 = undefined,

    pub fn init(allocator: std.mem.Allocator, config: Config) Error!Mixer {
        if (config.voices == 0 or config.voices > max_voices) return error.BadArgument;

        // Enough slots for `max_ms` and a margin, not the single-receiver
        // default of 64: this is multiplied by every voice.
        const capacity: u16 = @intCast(@min(64, config.max_ms / jitter.frame_ms + 4));

        const voices = try allocator.alloc(Voice, config.voices);
        errdefer allocator.free(voices);

        var made: usize = 0;
        errdefer for (voices[0..made]) |*v| {
            v.decoder.deinit();
            v.buffer.deinit(allocator);
        };

        for (voices) |*v| {
            var decoder = try codec.Decoder.init(allocator);
            errdefer decoder.deinit();
            const buffer = try jitter.Buffer.init(allocator, .{
                .target_ms = config.target_ms,
                .max_ms = config.max_ms,
                .capacity = capacity,
            });
            v.* = .{ .buffer = buffer, .decoder = decoder };
            made += 1;
        }

        return .{ .config = config, .voices = voices };
    }

    pub fn deinit(self: *Mixer, allocator: std.mem.Allocator) void {
        for (self.voices) |*v| {
            v.decoder.deinit();
            v.buffer.deinit(allocator);
        }
        allocator.free(self.voices);
        self.* = undefined;
    }

    /// Accepts a frame off the wire, whoever sent it.
    pub fn push(self: *Mixer, f: frame_mod.Frame) void {
        const voice = self.voiceFor(f.stream_id) orelse {
            self.refused += 1;
            return;
        };
        voice.quiet_pulls = 0;
        voice.buffer.push(f);
    }

    /// The voice already playing this stream, or a free one for it.
    fn voiceFor(self: *Mixer, stream_id: u32) ?*Voice {
        var free: ?*Voice = null;
        for (self.voices) |*v| {
            if (v.active) {
                if (v.buffer.stream_id == stream_id) return v;
            } else if (free == null) {
                free = v;
            }
        }

        const v = free orelse return null;
        v.active = true;
        v.quiet_pulls = 0;
        // The decoder last spoke with someone else's voice.
        v.decoder.reset();
        return v;
    }

    /// This transmission is over; what it still holds plays out.
    pub fn endStream(self: *Mixer, stream_id: u32) void {
        for (self.voices) |*v| {
            if (v.active and v.buffer.stream_id == stream_id) v.buffer.endStream();
        }
    }

    /// Every transmission is over — the room closed, the call ended.
    pub fn endAll(self: *Mixer) void {
        for (self.voices) |*v| {
            if (v.active) v.buffer.endStream();
        }
    }

    /// The next 20 ms, every voice summed. Returns the samples written to
    /// `out` — a whole frame — or 0 when nobody is heard. Called on the audio
    /// clock: it never blocks and never allocates.
    pub fn pull(self: *Mixer, out: []i16) usize {
        std.debug.assert(out.len >= codec.frame_size);

        var sum: [codec.frame_size]i32 = @splat(0);
        self.heard_count = 0;

        for (self.voices) |*v| {
            if (!v.active) continue;
            v.quiet_pulls +|= 1;

            const samples: usize = switch (v.buffer.pull()) {
                .silence => 0,
                .frame => |packet| v.decoder.decode(packet, &self.scratch) catch 0,
                .conceal => v.decoder.conceal(&self.scratch) catch 0,
                .recover => |next| v.decoder.recover(next, &self.scratch) catch 0,
            };

            if (samples > 0) {
                for (sum[0..samples], self.scratch[0..samples]) |*s, sample| s.* += sample;
                self.heard[self.heard_count] = v.buffer.stream_id.?;
                self.heard_count += 1;
            }

            if (v.buffer.ended and v.buffer.count == 0) {
                // Played out: the voice is free for the next stream.
                v.active = false;
            } else if (!v.buffer.ended and v.quiet_pulls * jitter.frame_ms >= self.config.idle_ms) {
                v.buffer.endStream();
            }
        }

        if (self.heard_count == 0) return 0;

        // Clipped, not scaled: scaling by the number of voices would make
        // everyone quieter the moment a second person laughs. Two voices
        // peaking together at full scale is rare in speech.
        for (out[0..codec.frame_size], sum) |*o, s| {
            o.* = @intCast(std.math.clamp(s, std.math.minInt(i16), std.math.maxInt(i16)));
        }
        return codec.frame_size;
    }

    /// The streams heard in the last frame returned by `pull`.
    pub fn speakers(self: *const Mixer) []const u32 {
        return self.heard[0..self.heard_count];
    }

    /// The play-out counters of every voice, added up. A frame refused for
    /// lack of a voice counts as dropped for lack of room.
    pub fn stats(self: *const Mixer) jitter.Buffer.Stats {
        var total: jitter.Buffer.Stats = .{};
        for (self.voices) |*v| {
            const s = v.buffer.stats;
            total.received += s.received;
            total.played += s.played;
            total.dropped_late += s.dropped_late;
            total.dropped_full += s.dropped_full;
            total.underruns += s.underruns;
            total.concealed += s.concealed;
        }
        total.received += self.refused;
        total.dropped_full += self.refused;
        return total;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// One talker: an encoder and the frames it produces, a tone at its own pitch.
const Talker = struct {
    encoder: codec.Encoder,
    stream_id: u32,
    seq: u16 = 0,
    phase: f32 = 0,
    pitch: f32,
    bytes: [frame_mod.max_frame_len]u8 = undefined,
    packet: [frame_mod.max_payload]u8 = undefined,

    fn init(stream_id: u32, pitch: f32) !Talker {
        return .{ .encoder = try codec.Encoder.init(testing.allocator, 24_000), .stream_id = stream_id, .pitch = pitch };
    }

    fn deinit(self: *Talker) void {
        self.encoder.deinit();
    }

    fn next(self: *Talker) !frame_mod.Frame {
        var pcm: [codec.frame_size]i16 = undefined;
        for (&pcm) |*s| {
            s.* = @intFromFloat(@sin(self.phase) * 6000.0);
            self.phase += 2.0 * std.math.pi * self.pitch / 48_000.0;
        }
        const payload = try self.encoder.encode(&pcm, &self.packet);
        const f: frame_mod.Frame = .{ .stream_id = self.stream_id, .seq = self.seq, .payload = payload };
        self.seq +%= 1;
        return f;
    }
};

fn contains(ids: []const u32, id: u32) bool {
    return std.mem.indexOfScalar(u32, ids, id) != null;
}

test "deux voix qui parlent ensemble sont entendues ensemble" {
    var mixer = try Mixer.init(testing.allocator, .{ .voices = 4, .target_ms = 40 });
    defer mixer.deinit(testing.allocator);

    var alice = try Talker.init(1, 300);
    defer alice.deinit();
    var bob = try Talker.init(2, 700);
    defer bob.deinit();

    var out: [codec.frame_size]i16 = undefined;
    var both: u32 = 0;
    for (0..20) |_| {
        mixer.push(try alice.next());
        mixer.push(try bob.next());
        if (mixer.pull(&out) == codec.frame_size and mixer.speakers().len == 2) both += 1;
    }

    // Avec un seul tampon, chaque trame de Bob coupait Alice, et l'inverse.
    try testing.expect(both >= 15);
    try testing.expect(contains(mixer.speakers(), 1));
    try testing.expect(contains(mixer.speakers(), 2));
}

test "une voix seule sort au bit près comme avec un seul tampon" {
    var mixer = try Mixer.init(testing.allocator, .{ .voices = 2, .target_ms = 40 });
    defer mixer.deinit(testing.allocator);

    var buffer = try jitter.Buffer.init(testing.allocator, .{ .target_ms = 40, .max_ms = 400 });
    defer buffer.deinit(testing.allocator);
    var decoder = try codec.Decoder.init(testing.allocator);
    defer decoder.deinit();

    var alice = try Talker.init(9, 440);
    defer alice.deinit();

    var mixed: [codec.frame_size]i16 = undefined;
    var alone: [codec.frame_size]i16 = undefined;
    for (0..20) |_| {
        const f = try alice.next();
        mixer.push(f);
        buffer.push(f);

        const n = mixer.pull(&mixed);
        const expected: usize = switch (buffer.pull()) {
            .frame => |p| try decoder.decode(p, &alone),
            else => 0,
        };
        try testing.expectEqual(expected, n);
        if (n > 0) try testing.expectEqualSlices(i16, &alone, &mixed);
    }
}

test "toutes les voix prises : un nouveau flux est refusé, personne n'est coupé" {
    var mixer = try Mixer.init(testing.allocator, .{ .voices = 2, .target_ms = 20 });
    defer mixer.deinit(testing.allocator);

    var a = try Talker.init(1, 300);
    defer a.deinit();
    var b = try Talker.init(2, 500);
    defer b.deinit();
    var c = try Talker.init(3, 800);
    defer c.deinit();

    var out: [codec.frame_size]i16 = undefined;
    for (0..5) |_| {
        mixer.push(try a.next());
        mixer.push(try b.next());
        mixer.push(try c.next());
        _ = mixer.pull(&out);
    }

    try testing.expectEqual(@as(u32, 5), mixer.refused);
    try testing.expect(!contains(mixer.speakers(), 3));
    try testing.expectEqual(@as(usize, 2), mixer.speakers().len);
}

test "une voix finie est jouée jusqu'au bout, puis rendue" {
    var mixer = try Mixer.init(testing.allocator, .{ .voices = 1, .target_ms = 120 });
    defer mixer.deinit(testing.allocator);

    var a = try Talker.init(1, 300);
    defer a.deinit();
    var b = try Talker.init(2, 600);
    defer b.deinit();

    // Trois trames, sous la cible, puis la fin : elles sortent quand même.
    for (0..3) |_| mixer.push(try a.next());
    mixer.endStream(1);

    var out: [codec.frame_size]i16 = undefined;
    for (0..3) |_| try testing.expectEqual(codec.frame_size, mixer.pull(&out));
    try testing.expectEqual(@as(usize, 0), mixer.pull(&out));

    // L'unique voix est libre : le flux suivant la prend.
    mixer.push(try b.next());
    try testing.expectEqual(@as(u32, 0), mixer.refused);
}

test "une voix muette trop longtemps est rendue sans qu'on l'annonce" {
    var mixer = try Mixer.init(testing.allocator, .{ .voices = 1, .target_ms = 20, .idle_ms = 200 });
    defer mixer.deinit(testing.allocator);

    var a = try Talker.init(1, 300);
    defer a.deinit();
    var b = try Talker.init(2, 600);
    defer b.deinit();

    mixer.push(try a.next());

    // Personne n'annonce la fin d'Alice (téléphone coupé dans un tunnel).
    var out: [codec.frame_size]i16 = undefined;
    for (0..20) |_| _ = mixer.pull(&out);

    mixer.push(try b.next());
    try testing.expectEqual(@as(u32, 0), mixer.refused);
}

test "le nombre de voix est borné" {
    try testing.expectError(error.BadArgument, Mixer.init(testing.allocator, .{ .voices = 0 }));
    try testing.expectError(error.BadArgument, Mixer.init(testing.allocator, .{ .voices = max_voices + 1 }));

    var mixer = try Mixer.init(testing.allocator, .{ .voices = max_voices });
    mixer.deinit(testing.allocator);
}
