//! Le tampon de lecture.
//!
//! Frames arrive from a WebSocket over TCP, which means they arrive **in
//! order and complete, or not at all** — there is no reordering to undo and
//! no loss to repair. What TCP does instead is *stall*: one retransmission on
//! a bad 4G link holds everything behind it, then the backlog lands at once.
//!
//! So this is not a classic jitter buffer fighting reordering. It has one
//! job: absorb a burst and feed playback at a constant rate. The whole design
//! follows from a single rule —
//!
//!   **When we are late, we drop. We never play faster.**
//!
//! Playing a backlog at speed is what makes audio sound sped-up and chipmunky,
//! and it never actually catches up because the words still take as long to
//! say. Dropping loses a fraction of a second and stays live. On a call as on
//! a push-to-talk channel, being current beats being complete.
//!
//! The buffer holds *encoded* frames, not decoded audio: an Opus packet is a
//! tenth the size of its PCM, and decoding at pull time is what lets a gap be
//! rebuilt by the codec — from the next packet's FEC copy, or by concealment —
//! instead of splicing silence in.

const std = @import("std");
const frame_mod = @import("frame.zig");

/// Every frame is 20 ms of audio. This is fixed by the encoder, and having it
/// as a constant is what turns "how many frames are queued" into milliseconds.
pub const frame_ms: u32 = 20;

/// Above this many missing frames, a gap is not a gap but a resynchronisation:
/// concealing seconds of audio would just be noise.
pub const max_concealed_gap: u16 = 10;

pub const Config = struct {
    /// How much audio to gather before playback starts. Too low and the first
    /// hiccup underruns; too high and the conversation feels laggy. Six frames
    /// is a compromise that survives a typical mobile stall.
    target_ms: u32 = 120,

    /// Above this we are no longer buffering, we are behind. Frames get
    /// dropped until we are back to `target_ms`.
    max_ms: u32 = 400,

    /// Hard ceiling on stored frames, independent of the millisecond budget —
    /// a misbehaving sender must not be able to grow this without bound.
    capacity: u16 = 64,
};

pub const PullResult = union(enum) {
    /// Nothing to play: still filling up, or the stream ended.
    silence,
    /// Play this Opus packet.
    frame: []const u8,
    /// One frame the sender never got to us. Ask the decoder to invent it —
    /// Opus does this far better than inserting silence.
    conceal,
    /// The last frame of a gap, rebuilt from the forward error correction
    /// carried by this packet — the one that follows the gap. The packet stays
    /// queued: the next pull plays it as a normal frame.
    recover: []const u8,
};

const Slot = struct {
    seq: u16,
    len: u16,
    /// Frames missing just before this one. Kept on the frame rather than on
    /// the buffer, so the hole is filled where it is in the stream, after the
    /// frames already queued — not ahead of them.
    gap: u16,
    bytes: [frame_mod.max_payload]u8,
};

pub const Buffer = struct {
    config: Config,

    slots: []Slot,
    head: u16 = 0,
    count: u16 = 0,

    /// The transmission we are currently playing: one press of the button on a
    /// push-to-talk channel, one call on a call. Null before the first frame.
    stream_id: ?u32 = null,
    /// The sender said this transmission is over. What is queued still plays,
    /// even under `target_ms`, and running dry is then the end, not an underrun.
    ended: bool = false,
    /// Sequence of the last frame accepted, to spot gaps.
    last_seq: u16 = 0,
    /// Whether `last_seq` means anything yet for the current stream. Gap
    /// detection has to stay off until a first frame has set the reference.
    started: bool = false,
    /// False until `target_ms` has accumulated; playback holds off until then.
    playing: bool = false,

    /// Counters, kept because the only honest way to tune `target_ms` is to
    /// look at what a real day on a real network actually did.
    stats: Stats = .{},

    pub const Stats = struct {
        received: u32 = 0,
        played: u32 = 0,
        dropped_late: u32 = 0,
        dropped_full: u32 = 0,
        underruns: u32 = 0,
        /// Frames rebuilt to cover a gap, by concealment or from FEC.
        concealed: u32 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !Buffer {
        return .{
            .config = config,
            .slots = try allocator.alloc(Slot, config.capacity),
        };
    }

    pub fn deinit(self: *Buffer, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn bufferedMs(self: *const Buffer) u32 {
        return @as(u32, self.count) * frame_ms;
    }

    /// Accepts a frame off the wire.
    pub fn push(self: *Buffer, f: frame_mod.Frame) void {
        self.stats.received += 1;

        // A different transmission: whatever is queued belongs to the previous
        // talker and must not be played over the new one.
        if (self.stream_id) |current| {
            if (current != f.stream_id) self.resetTo(f.stream_id);
        } else {
            self.resetTo(f.stream_id);
        }

        var gap: u16 = 0;
        if (self.started) {
            const distance = frame_mod.distance(self.last_seq, f.seq);
            // 0 is a duplicate; anything above 1 means the server dropped
            // frames in between — under its rate limit, typically.
            if (distance == 0) return;
            const missing = distance - 1;
            gap = if (missing > max_concealed_gap) 0 else missing;
        }
        self.last_seq = f.seq;
        self.started = true;

        if (self.count == self.config.capacity) {
            self.dropOldest();
            self.stats.dropped_full += 1;
        }

        const slot = &self.slots[(self.head + self.count) % self.config.capacity];
        slot.seq = f.seq;
        slot.len = @intCast(f.payload.len);
        slot.gap = gap;
        @memcpy(slot.bytes[0..f.payload.len], f.payload);
        self.count += 1;

        // The burst case. Drop from the *front*: those are the oldest words,
        // and live, the newest ones are the ones worth keeping.
        while (self.bufferedMs() > self.config.max_ms) {
            self.dropOldest();
            self.stats.dropped_late += 1;
        }

        // A frame arriving after the end was announced is the tail of the
        // sentence, late: it plays now rather than waiting for a target that
        // will never be reached.
        if (!self.playing and (self.ended or self.bufferedMs() >= self.config.target_ms)) {
            self.playing = true;
        }
    }

    /// Asks for the next 20 ms to play. Called on the audio clock, so it must
    /// always answer immediately and never block.
    pub fn pull(self: *Buffer) PullResult {
        if (!self.playing) return .silence;

        if (self.count == 0) {
            // Go back to filling rather than stuttering one frame at a time —
            // a single rebuffer is less unpleasant than a rattle. After the end
            // of a transmission this is simply the end, not an underrun.
            self.playing = false;
            if (!self.ended) self.stats.underruns += 1;
            return .silence;
        }

        const slot = &self.slots[self.head];

        // A hole before this frame: fill it one 20 ms at a time, on the clock.
        // The last missing frame has its FEC copy inside this very packet.
        if (slot.gap > 0) {
            slot.gap -= 1;
            self.stats.concealed += 1;
            if (slot.gap == 0) return .{ .recover = slot.bytes[0..slot.len] };
            return .conceal;
        }

        self.head = (self.head + 1) % self.config.capacity;
        self.count -= 1;
        self.stats.played += 1;

        return .{ .frame = slot.bytes[0..slot.len] };
    }

    /// Ends the current transmission. Anything still queued is played out,
    /// even under `target_ms` — the last word of a sentence is worth the few
    /// milliseconds, and nothing else is coming to push the buffer over it.
    pub fn endStream(self: *Buffer) void {
        if (self.stream_id == null) return;
        self.ended = true;
        if (self.count > 0) self.playing = true;
    }

    fn dropOldest(self: *Buffer) void {
        if (self.count == 0) return;
        self.head = (self.head + 1) % self.config.capacity;
        self.count -= 1;
    }

    fn resetTo(self: *Buffer, stream_id: u32) void {
        self.head = 0;
        self.count = 0;
        self.playing = false;
        self.ended = false;
        self.stream_id = stream_id;
        // Not the stats: those count the whole session, and resetting them
        // per transmission would hide exactly the pattern worth seeing — a
        // network that drops audio on every third transmission.
        self.started = false;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
//
// All of this runs on a desktop. That is the point of keeping the buffer free
// of any audio device: the awkward cases — a stall, a burst, a talker cut off
// mid-word — are reproducible here, in milliseconds, without a phone.

const testing = std.testing;

/// The payload carries its own sequence number so a test can ask *which*
/// frames came out, not merely how many. `push` copies immediately, so the
/// shared scratch buffer is safe.
fn frameOf(stream_id: u32, seq: u16, tag: u8) frame_mod.Frame {
    const scratch = struct {
        var buf: [4]u8 = undefined;
    };
    scratch.buf = .{ tag, @truncate(seq), @truncate(seq >> 8), 0 };
    return .{ .stream_id = stream_id, .seq = seq, .payload = &scratch.buf };
}

/// The sequence number a played frame was built with.
fn seqOf(payload: []const u8) u16 {
    return @as(u16, payload[1]) | (@as(u16, payload[2]) << 8);
}

test "playback holds off until the target is buffered" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 100, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    // Four frames is 80 ms — under target, so nothing plays yet.
    for (0..4) |i| buf.push(frameOf(1, @intCast(i), 0xAA));
    try testing.expectEqual(PullResult.silence, buf.pull());

    // The fifth crosses 100 ms and playback starts.
    buf.push(frameOf(1, 4, 0xAA));
    try testing.expect(buf.pull() == .frame);
}

test "a burst is dropped, never played fast" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 60, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    // Thirty frames land at once — 600 ms of backlog after a stall.
    for (0..30) |i| buf.push(frameOf(1, @intCast(i), 0xBB));

    // The buffer holds at most max_ms, so the excess was dropped rather than
    // queued for a sped-up catch-up.
    try testing.expect(buf.bufferedMs() <= 200);
    try testing.expect(buf.stats.dropped_late > 0);

    // And it is the *oldest* audio that went: what comes out next is the tail
    // of the burst, which is what "stay live" means. Ten frames fit in 200 ms,
    // so playback resumes at 20 and not at 0.
    const result = buf.pull();
    try testing.expect(result == .frame);
    try testing.expectEqual(@as(u16, 20), seqOf(result.frame));
}

test "an underrun rebuffers instead of stuttering" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 40, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    for (0..2) |i| buf.push(frameOf(1, @intCast(i), 0xCC));
    try testing.expect(buf.pull() == .frame);
    try testing.expect(buf.pull() == .frame);

    // Nothing left: silence, and playback goes back to filling.
    try testing.expectEqual(PullResult.silence, buf.pull());
    try testing.expectEqual(@as(u32, 1), buf.stats.underruns);
    try testing.expect(!buf.playing);
}

test "a gap is concealed one frame per pull, the last one from FEC" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 20, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    buf.push(frameOf(1, 0, 0xDD));
    try testing.expect(buf.pull() == .frame);

    // Frames 1, 2 and 3 never arrived — the server dropped them.
    buf.push(frameOf(1, 4, 0xDD));

    // Three pulls for three missing frames: playback stays on the clock.
    try testing.expect(buf.pull() == .conceal);
    try testing.expect(buf.pull() == .conceal);

    // The third is rebuilt from the FEC copy that frame 4 carries…
    const recovered = buf.pull();
    try testing.expect(recovered == .recover);
    try testing.expectEqual(@as(u16, 4), seqOf(recovered.recover));

    // …and frame 4 then plays as itself.
    const next = buf.pull();
    try testing.expect(next == .frame);
    try testing.expectEqual(@as(u16, 4), seqOf(next.frame));

    try testing.expectEqual(@as(u32, 3), buf.stats.concealed);
}

test "a single missing frame is rebuilt from FEC straight away" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 20, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    buf.push(frameOf(1, 0, 0xD1));
    try testing.expect(buf.pull() == .frame);
    buf.push(frameOf(1, 2, 0xD1));

    try testing.expect(buf.pull() == .recover);
    try testing.expect(buf.pull() == .frame);
}

test "a gap is filled where it is, after the frames already queued" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 60, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    // Frames 0..2 are queued and playing; 3 is lost; 4 arrives.
    for (0..3) |i| buf.push(frameOf(1, @intCast(i), 0xD2));
    buf.push(frameOf(1, 4, 0xD2));

    // The queued frames come first, in order — the hole is not played ahead
    // of them, which would splice 2 onto 4 and put the gap in the wrong place.
    for (0..3) |i| {
        const result = buf.pull();
        try testing.expect(result == .frame);
        try testing.expectEqual(@as(u16, @intCast(i)), seqOf(result.frame));
    }
    try testing.expect(buf.pull() == .recover);
    try testing.expectEqual(@as(u16, 4), seqOf(buf.pull().frame));
}

test "a huge gap resynchronises rather than concealing seconds of audio" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 20, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    buf.push(frameOf(1, 0, 0xEE));
    try testing.expect(buf.pull() == .frame);

    buf.push(frameOf(1, 500, 0xEE));
    try testing.expect(buf.pull() == .frame);
    try testing.expectEqual(@as(u32, 0), buf.stats.concealed);
}

test "a duplicate frame is ignored" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 20, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    buf.push(frameOf(1, 0, 0xF0));
    buf.push(frameOf(1, 0, 0xF0));
    try testing.expectEqual(@as(u16, 1), buf.count);
}

test "a new talker does not inherit the previous one's backlog" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 200, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    // Alice queues up audio that never got played.
    for (0..5) |i| buf.push(frameOf(1, @intCast(i), 0x01));
    try testing.expectEqual(@as(u16, 5), buf.count);

    // Bob presses. Alice's words must not come out of Bob's transmission.
    buf.push(frameOf(2, 0, 0x02));
    try testing.expectEqual(@as(u16, 1), buf.count);
    try testing.expectEqual(@as(u32, 2), buf.stream_id.?);
}

test "the end of a transmission plays out even under the target" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 120, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    // A short « oui » : 80 ms, under the 120 ms target.
    for (0..4) |i| buf.push(frameOf(1, @intCast(i), 0x21));
    try testing.expectEqual(PullResult.silence, buf.pull());

    buf.endStream();
    for (0..4) |i| {
        const result = buf.pull();
        try testing.expect(result == .frame);
        try testing.expectEqual(@as(u16, @intCast(i)), seqOf(result.frame));
    }

    // Running dry after the end is the end, not a network problem.
    try testing.expectEqual(PullResult.silence, buf.pull());
    try testing.expectEqual(@as(u32, 0), buf.stats.underruns);
}

test "the last word survives an underrun just before the end" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 60, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    for (0..3) |i| buf.push(frameOf(1, @intCast(i), 0x22));
    for (0..3) |_| try testing.expect(buf.pull() == .frame);
    try testing.expectEqual(PullResult.silence, buf.pull()); // underrun

    // Two more frames trickle in — under target — then the talker releases.
    buf.push(frameOf(1, 3, 0x22));
    buf.push(frameOf(1, 4, 0x22));
    buf.endStream();

    try testing.expectEqual(@as(u16, 3), seqOf(buf.pull().frame));
    try testing.expectEqual(@as(u16, 4), seqOf(buf.pull().frame));
}

test "a frame arriving after the end announcement still plays" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 120, .max_ms = 400 });
    defer buf.deinit(testing.allocator);

    buf.push(frameOf(1, 0, 0x23));
    buf.endStream();
    try testing.expect(buf.pull() == .frame);

    // The control event overtook the last frame: same transmission, so it is
    // the tail of the sentence, not a new talker to wait for.
    buf.push(frameOf(1, 1, 0x23));
    try testing.expectEqual(@as(u16, 1), seqOf(buf.pull().frame));

    // And the next transmission starts afresh, with its own target.
    buf.push(frameOf(2, 0, 0x24));
    try testing.expect(!buf.ended);
    try testing.expectEqual(PullResult.silence, buf.pull());
}

test "capacity is a hard ceiling whatever the millisecond budget says" {
    var buf = try Buffer.init(testing.allocator, .{
        .target_ms = 20,
        .max_ms = 100_000, // deliberately absurd
        .capacity = 8,
    });
    defer buf.deinit(testing.allocator);

    for (0..50) |i| buf.push(frameOf(1, @intCast(i), 0x07));
    try testing.expectEqual(@as(u16, 8), buf.count);
    try testing.expect(buf.stats.dropped_full > 0);
}

test "a steady stream plays every frame it receives" {
    var buf = try Buffer.init(testing.allocator, .{ .target_ms = 60, .max_ms = 200 });
    defer buf.deinit(testing.allocator);

    // Prime the buffer, then alternate push and pull as a real clock would.
    for (0..3) |i| buf.push(frameOf(1, @intCast(i), 0x11));

    var seq: u16 = 3;
    var played: u32 = 0;
    while (seq < 100) : (seq += 1) {
        buf.push(frameOf(1, seq, 0x11));
        if (buf.pull() == .frame) played += 1;
    }

    try testing.expectEqual(@as(u32, 0), buf.stats.dropped_late);
    try testing.expectEqual(@as(u32, 0), buf.stats.underruns);
    try testing.expectEqual(@as(u32, 97), played);
}
