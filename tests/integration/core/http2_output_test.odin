package saba_core

import async "shared:async"
import "core:mem"
import "core:strconv"
import "core:sync"
import "core:testing"
import "core:time"

// An HTTP/2 connection writes what its engine has queued in as few writes as
// it can: the frames are packed into one buffer. It used to write every
// frame header and every payload on its own, two writes and two TLS records
// for each DATA frame, and a write completes only a turn after it starts.

// The body of /pattern/<seed>: its length and every byte follow from the seed.
h2o_pattern_size :: proc(seed: int) -> int {
	return 300 * mem.Kilobyte + seed * 4099
}

h2o_pattern :: proc(seed, index: int) -> u8 {
	return u8((index * (2 * seed + 3) + seed * 17) % 251)
}

h2o_pattern_response :: proc(request: ^Request) -> Response {
	seed, parsed := strconv.parse_int(request.path[len("/pattern/"):], 10)
	if !parsed || seed < 0 || seed > 64 {
		return {status = .Bad_Request}
	}
	body, error := make([]u8, h2o_pattern_size(seed), request.allocator)
	if error != nil {
		return {status = .Service_Unavailable}
	}
	for &value, index in body {
		value = h2o_pattern(seed, index)
	}
	return {status = .OK, body = body}
}

// A preface that grants the server all the credit a test body needs: the
// largest stream window and as much for the connection.
h2o_open :: proc(peer: ^H2W_Peer, wire: ^[dynamic]u8) -> bool {
	h2w_frame(wire, 8, 0, 0, []u8{0x7f, 0xff, 0, 0})
	return h2w_preface(peer, []u8{0, 4, 0x7f, 0xff, 0xff, 0xff}) && h2w_send(peer, wire[:])
}

// Packing keeps wire order, takes a single part as it is, and stops at what
// its buffer holds: the rest stays with the engine for the next write.
@(test)
h2_output_parts_are_packed_in_wire_order :: proc(t: ^testing.T) {
	session := new(HTTP2_Session)
	defer free(session)
	session.allocator = context.allocator
	defer delete(session.staging)

	lone := []u8{1, 2, 3}
	packed := h2_pack_output(session, [][]u8{lone})
	testing.expect(t, raw_data(packed) == raw_data(lone) && len(packed) == 3, "a single part was copied")

	head := []u8{10, 11, 12, 13, 14, 15, 16, 17, 18}
	body := []u8{20, 21, 22}
	tail := []u8{30}
	packed = h2_pack_output(session, [][]u8{head, body, tail})
	testing.expect(t, raw_data(packed) == raw_data(session.staging_small[:]), "small output left the session")
	testing.expect(t, session.staging == nil)
	if testing.expect_value(t, len(packed), 13) {
		expected := [13]u8{10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 21, 22, 30}
		for value, index in packed {
			testing.expect_value(t, value, expected[index])
		}
	}

	// Five frames of a body: more than one write holds.
	payload := make([]u8, H2_FRAME_BYTES)
	defer delete(payload)
	for &value, index in payload {
		value = u8(index % 249)
	}
	parts: [10][]u8
	for index in 0 ..< 5 {
		parts[2 * index] = head
		parts[2 * index + 1] = payload
	}
	packed = h2_pack_output(session, parts[:])
	testing.expect_value(t, len(packed), H2_STAGING_BYTES)
	testing.expect(t, raw_data(packed) == raw_data(session.staging))
	intact := true
	at := 0
	for part in parts {
		for value in part {
			if at == len(packed) {
				break
			}
			intact &&= packed[at] == value
			at += 1
		}
	}
	testing.expect(t, intact && at == H2_STAGING_BYTES, "the packed bytes are not the parts in order")
}

// Three bodies at once, each with content of its own: every stream's frames
// arrive whole and in order, however the writes were packed.
@(test)
h2_streams_stay_intact_through_gathered_writes :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		STREAMS :: 3
		wire: [dynamic]u8
		defer delete(wire)
		for index in 0 ..< STREAMS {
			path := [16]u8{}
			text := strconv.write_int(path[:], i64(index + 1), 10)
			target := make([]u8, len("/pattern/") + len(text), context.temp_allocator)
			copy(target, "/pattern/")
			copy(target[len("/pattern/"):], text)
			h2w_get(&wire, u32(2 * index + 1), string(target))
		}
		if !testing.expect(t, h2o_open(peer, &wire)) {
			return
		}
		received: [STREAMS]int
		intact: [STREAMS]bool = true
		ended := 0
		for ended < STREAMS {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7 && frame.kind != 3, "a stream ended early") {
				return
			}
			if frame.stream == 0 || frame.stream % 2 == 0 || frame.stream > 2 * STREAMS {
				continue
			}
			index := int(frame.stream / 2)
			if frame.kind == 0 {
				for value in frame.payload {
					intact[index] &&= value == h2o_pattern(index + 1, received[index])
					received[index] += 1
				}
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				ended += 1
			}
		}
		for index in 0 ..< STREAMS {
			testing.expect_value(t, received[index], h2o_pattern_size(index + 1))
			testing.expectf(t, intact[index], "stream %d arrived changed", 2 * index + 1)
		}
	})
}

// A body leaves several frames to a write, and a small response whole in one.
// A connection that is idle again holds no buffer for it.
@(test)
h2_one_write_carries_several_frames :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/default")
		if !testing.expect(t, h2o_open(peer, &wire)) || !h2w_quiet(t, peer) {
			return
		}
		// Reads stream to its end; the DATA frames that carried content.
		read :: proc(t: ^testing.T, peer: ^H2W_Peer, stream: u32) -> (frames: int, ok: bool) {
			for {
				frame, received := h2w_next(peer, true)
				if !testing.expect(t, received && frame.kind != 7 && frame.kind != 3, "connection ended before the response") {
					return 0, false
				}
				if frame.stream != stream {
					continue
				}
				if frame.kind == 0 && len(frame.payload) > 0 {
					frames += 1
				}
				if frame.kind <= 1 && frame.flags & 1 != 0 {
					return frames, true
				}
			}
		}
		if _, ok := read(t, peer, 1); !ok {
			return
		}
		session := h2w_parent(t, state)
		if session == nil {
			return
		}
		parent := sync.atomic_load(&state.parent)
		// The turns of that exchange are over by now: the connection is idle.
		time.sleep(200 * time.Millisecond)
		idle, _ := async.budget_snapshot(parent.resource_connection)

		// One small response: its head, its body and its end in one write.
		before := sync.atomic_load(&session.writes)
		clear(&wire)
		h2w_get(&wire, 3, "/default")
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		if _, ok := read(t, peer, 3); !ok {
			return
		}
		time.sleep(100 * time.Millisecond)
		testing.expect_value(t, sync.atomic_load(&session.writes) - before, u64(1))

		// 4 MiB: 256 full frames.
		before = sync.atomic_load(&session.writes)
		turned := sync.atomic_load(&session.turns)
		clear(&wire)
		h2w_get(&wire, 5, "/blob")
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		frames, ok := read(t, peer, 5)
		if !ok {
			return
		}
		time.sleep(200 * time.Millisecond)
		writes := sync.atomic_load(&session.writes) - before
		testing.expect_value(t, frames, 4 * mem.Megabyte / H2_FRAME_BYTES)
		// Every write but the last is full: 64 KiB of a body that leaves in
		// frames of 16 KiB and nine bytes each.
		testing.expectf(
			t,
			writes > 0 && int(writes) <= (frames * (H2_FRAME_BYTES + 9) + H2_STAGING_BYTES - 1) / H2_STAGING_BYTES + 1,
			"%d writes for %d frames",
			writes,
			frames,
		)
		// A write leaves as several TLS records, and the connection sees them
		// all off in the turn that started it: a turn to start a write and one
		// to take its result, where every record used to cost two more.
		turns := sync.atomic_load(&session.turns) - turned
		testing.expectf(t, turns <= 4 * writes, "%d turns for %d writes", turns, writes)

		// Idle again: the buffer its writes were packed in is given back. A
		// stream record the connection came to need stays, and is a fraction
		// of that buffer.
		after, _ := async.budget_snapshot(parent.resource_connection)
		testing.expectf(
			t,
			after.used.bytes < idle.used.bytes + H2_STAGING_BYTES / 2,
			"an idle connection holds %d bytes, %d before its downloads",
			after.used.bytes,
			idle.used.bytes,
		)
	})
}

// Many streams answered at once cost passes in proportion to the work. A
// connection used to count the engine's walk over its streams as progress,
// and ran pass after pass while it waited for a write: four times the passes
// here, and under a client that keeps every stream busy eight times the
// processor time of the requests it served.
@(test)
h2_busy_connection_passes_over_work_only :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		ROUNDS :: 20
		STREAMS :: 24
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/default")
		if !testing.expect(t, h2o_open(peer, &wire)) || !h2w_quiet(t, peer) {
			return
		}
		session := h2w_parent(t, state)
		if session == nil {
			return
		}
		next := u32(3)
		before := sync.atomic_load(&session.passes)
		for _ in 0 ..< ROUNDS {
			clear(&wire)
			first := next
			for _ in 0 ..< STREAMS {
				h2w_get(&wire, next, "/default")
				next += 2
			}
			if !testing.expect(t, h2w_send(peer, wire[:])) {
				return
			}
			ended := 0
			for ended < STREAMS {
				frame, ok := h2w_next(peer, true)
				if !testing.expect(t, ok && frame.kind != 7, "connection ended under a burst of requests") {
					return
				}
				if !testing.expect(t, frame.kind != 3, "a stream of the burst was reset") {
					return
				}
				if frame.stream >= first && frame.stream % 2 == 1 && frame.kind <= 1 && frame.flags & 1 != 0 {
					ended += 1
				}
			}
		}
		passes := sync.atomic_load(&session.passes) - before
		requests := u64(ROUNDS * STREAMS)
		testing.expectf(t, passes <= 16 * requests, "%d passes for %d requests", passes, requests)
	})
}
