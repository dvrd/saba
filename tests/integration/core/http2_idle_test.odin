package saba_core

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import budget "shared:async/budget"

// What a connection may hold once it has served one stream at a time and
// gone quiet: TLS (about 74 KiB), the session with its input buffer, and what
// the engine keeps before it serves anything. The server's whole budget
// divided by this is how many idle HTTP/2 connections it can hold, so growth
// here is growth of every deployment's memory. Measured: 201134 bytes.
H2I_IDLE_BYTES :: 208 * mem.Kilobyte
// What each further stream it has had open at once adds for good: the
// engine's record of a stream, which it keeps for the next one. Measured:
// 4078 bytes.
H2I_STREAM_BYTES :: 5 * mem.Kilobyte

@(test)
h2_idle_connection_holds_a_bounded_budget :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		// Sends GETs on the streams first, first + 2, ... and reads to the end of each.
		exchange :: proc(t: ^testing.T, peer: ^H2W_Peer, first: u32, count: int) -> bool {
			wire: [dynamic]u8
			defer delete(wire)
			for i in 0 ..< count {
				h2w_get(&wire, first + u32(2 * i), "/")
			}
			if !testing.expect(t, h2w_send(peer, wire[:])) {
				return false
			}
			for ended := 0; ended < count; {
				frame, ok := h2w_next(peer, true)
				if !testing.expect(t, ok, "connection ended before its responses") {
					return false
				}
				if frame.kind == 0 && frame.flags & 1 != 0 {
					ended += 1
				}
			}
			return true
		}

		if !testing.expect(t, h2w_preface(peer)) || !exchange(t, peer, 1, 1) {
			return
		}
		parent := sync.atomic_load(&state.parent)
		if !testing.expect(t, parent != nil) {
			return
		}
		// The turns of that exchange are over by now: the connection is idle.
		time.sleep(200 * time.Millisecond)
		one, _ := budget.snapshot(parent.resource_connection)
		testing.expectf(t, one.used.bytes <= H2I_IDLE_BYTES, "an idle connection holds %d bytes", one.used.bytes)

		// Eight streams at once, and idle again.
		STREAMS :: 8
		if !exchange(t, peer, 3, STREAMS) {
			return
		}
		time.sleep(200 * time.Millisecond)
		many, _ := budget.snapshot(parent.resource_connection)
		grown := int(many.used.bytes) - int(one.used.bytes)
		// A record for each of them, and one that a stream just ended still held.
		testing.expectf(
			t,
			grown <= STREAMS * H2I_STREAM_BYTES,
			"%d streams at once left the idle connection %d bytes larger",
			STREAMS,
			grown,
		)
	})
}
