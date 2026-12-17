package saba_core

import "shared:async/tls"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import hpack "shared:async/http/hpack"
import h2 "shared:async/http/v2"

// HTTP semantics of the HTTP/2 owner as a hand-framed peer sees them: field
// sections, statuses and refusals, read through the h2w loopback fixture.

// The peer's side of the server's HPACK context, for tests that read more
// than a static-table status. Every HEADERS frame on the connection must pass
// through it, in order.
H2W_Decoder :: struct {
	decoder: hpack.Decoder,
	section: hpack.Field_Section,
}

h2w_decoder_init :: proc(d: ^H2W_Decoder) {
	assert(hpack.decoder_init(&d.decoder, hpack.DEFAULT_LIMITS, 4096, context.allocator) == nil)
	assert(hpack.section_init(&d.section, hpack.DEFAULT_LIMITS, context.allocator) == nil)
}

h2w_decoder_destroy :: proc(d: ^H2W_Decoder) {
	hpack.section_destroy(&d.section)
	hpack.decoder_destroy(&d.decoder)
}

// The fields of one complete HEADERS frame, valid until the next call.
h2w_decode :: proc(d: ^H2W_Decoder, frame: H2W_Frame) -> ([]hpack.Field, bool) {
	if frame.kind != 1 || frame.flags & 0x4 == 0 {
		return nil, false
	}
	block := frame.payload
	if frame.flags & 0x8 != 0 && len(block) > 0 {
		pad := int(block[0])
		if 1 + pad > len(block) {
			return nil, false
		}
		block = block[1:len(block) - pad]
	}
	if frame.flags & 0x20 != 0 {
		if len(block) < 5 {
			return nil, false
		}
		block = block[5:]
	}
	_ = hpack.section_reset(&d.section)
	if hpack.decoder_begin(&d.decoder, &d.section) != nil {
		return nil, false
	}
	for _ in 0 ..< 64 {
		result := hpack.decoder_feed(&d.decoder, block, true, 1 << 16)
		block = block[result.consumed:]
		switch result.status {
		case .Ready:
			return hpack.section_fields(&d.section)
		case .Failed:
			return nil, false
		case .Need_Input, .Yield:
		}
	}
	return nil, false
}

h2w_field :: proc(fields: []hpack.Field, name: string) -> (string, bool) {
	for field in fields {
		if field.name == name {
			return field.value, true
		}
	}
	return "", false
}

// RFC 9110 sections 6.4.1 and 8.6: a 204 carries no content and no
// Content-Length; a HEAD response carries the length a GET would have, and
// no content. The engine refuses to send a 204 with a Content-Length, so a
// Saba that added one would reset the stream instead of answering.
@(test)
h2_no_content_and_head_responses_carry_the_right_content_length :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/empty")
		h2w_headers(&wire, 3, true, {{":method", "HEAD"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}})
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		ended: [2]bool
		for !ended[0] || !ended[1] {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before both responses") {
				return
			}
			if frame.stream != 1 && frame.stream != 3 {
				continue
			}
			if !testing.expectf(t, frame.kind != 3, "stream %d was reset instead of answered", frame.stream) {
				return
			}
			testing.expectf(t, frame.kind != 0 || len(frame.payload) == 0, "stream %d carried content", frame.stream)
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				status, _ := h2w_field(fields, ":status")
				length, has_length := h2w_field(fields, "content-length")
				if frame.stream == 1 {
					testing.expect_value(t, status, "204")
					testing.expect(t, !has_length, "a 204 response carries content-length")
				} else {
					testing.expect_value(t, status, "200")
					testing.expectf(t, has_length && length == "2", "HEAD content-length %q, not the GET length 2", length)
				}
			}
			ended[frame.stream / 2] ||= frame.kind <= 1 && frame.flags & 1 != 0
		}
	})
}

// A HEAD request answered 204 is still a 204: no Content-Length, although
// other HEAD responses carry one. With one, the engine would refuse the
// response and the stream would be reset.
@(test)
h2_head_answered_no_content_carries_no_content_length :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(&wire, 1, true, {{":method", "HEAD"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/empty"}})
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the response") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a HEAD answered 204 was reset") {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				status, _ := h2w_field(fields, ":status")
				_, has_length := h2w_field(fields, "content-length")
				testing.expect_value(t, status, "204")
				testing.expect(t, !has_length, "a 204 answer to HEAD carries content-length")
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				return
			}
		}
	})
}

// RFC 9110 section 6.5.1: framing, routing, authentication, content metadata,
// cache directives and cookies are not trailer fields. A handler's are dropped
// (HTTP/3 drops the same ones) and the rest of the trailer section is sent.
@(test)
h2_forbidden_trailer_fields_are_dropped :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/forbidden-trailers")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		sections := 0
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the trailers") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a response with trailers was reset") {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable field section") {
					return
				}
				sections += 1
				if sections == 2 {
					testing.expect_value(t, len(fields), 1)
					value, found := h2w_field(fields, "grpc-status")
					testing.expect(t, found && value == "0", "the allowed trailer was not sent")
					for name in ([]string{"set-cookie", "authorization", "cache-control", "content-type"}) {
						_, sent := h2w_field(fields, name)
						testing.expectf(t, !sent, "forbidden trailer %s was sent", name)
					}
				}
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect_value(t, sections, 2)
	})
}

// Connection-specific fields are not HTTP/2 fields (RFC 9113 section 8.2.2).
// A handler's Connection or Transfer-Encoding is dropped, never sent, and the
// rest of its response is delivered.
@(test)
h2_connection_specific_response_headers_are_dropped :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/hop")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		headers, body := false, 0
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the response") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a response with connection-specific headers was reset") {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				headers = true
				status, _ := h2w_field(fields, ":status")
				testing.expect_value(t, status, "200")
				kept, _ := h2w_field(fields, "x-kept")
				testing.expect_value(t, kept, "yes")
				for name in ([]string{"connection", "keep-alive", "transfer-encoding", "upgrade"}) {
					_, present := h2w_field(fields, name)
					testing.expectf(t, !present, "%s reached the HTTP/2 response", name)
				}
			}
			if frame.kind == 0 {
				body += len(frame.payload)
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect(t, headers, "no response field section")
		testing.expect_value(t, body, 3)
	})
}

// A streamed response drops the same connection-specific fields as a buffered
// one: the stream is answered, not reset.
@(test)
h2_streamed_connection_specific_response_headers_are_dropped :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/hop-stream")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		headers, body := false, 0
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the response") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a streamed response with connection-specific headers was reset") {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				headers = true
				status, _ := h2w_field(fields, ":status")
				testing.expect_value(t, status, "200")
				kept, _ := h2w_field(fields, "x-kept")
				testing.expect_value(t, kept, "yes")
				for name in ([]string{"connection", "keep-alive", "transfer-encoding", "upgrade"}) {
					_, present := h2w_field(fields, name)
					testing.expectf(t, !present, "%s reached the HTTP/2 response", name)
				}
			}
			if frame.kind == 0 {
				body += len(frame.payload)
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect(t, headers, "no response field section")
		testing.expect_value(t, body, 10)
	})
}

// Cookies and credentials a response sets are sent never indexed, so no
// HPACK table along the way keeps them.
@(test)
h2_credentials_are_never_indexed :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/cookie")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		headers := false
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the response") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "the response was reset") {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				headers = true
				seen := 0
				for field in fields {
					switch field.name {
					case "set-cookie", "authorization":
						seen += 1
						testing.expectf(t, field.never_indexed, "%s was indexed", field.name)
					case "x-plain":
						seen += 1
						testing.expect(t, !field.never_indexed, "x-plain was sent never indexed")
					}
				}
				testing.expect_value(t, seen, 3)
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect(t, headers, "no response field section")
	})
}

// An extended CONNECT the server cannot take is refused before any handler
// runs: one that ends its stream at once, and one whose target no handler
// expects (an empty :path, which the engine admits for a non-HTTP scheme).
// REFUSED_STREAM tells the client nothing was processed. The connection
// keeps serving.
@(test)
h2_unusable_extended_connect_is_refused_before_the_handler :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(
			&wire,
			1,
			true,
			{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/tunnel"}},
		)
		h2w_headers(
			&wire,
			3,
			false,
			{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "wss"}, {":authority", "localhost"}, {":path", ""}},
		)
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		codes := [2]u32{max(u32), max(u32)}
		for codes[0] == max(u32) || codes[1] == max(u32) {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before both tunnels were refused") {
				return
			}
			if frame.stream != 1 && frame.stream != 3 {
				continue
			}
			if !testing.expectf(t, frame.kind == 3, "stream %d was answered (frame type %d), not refused", frame.stream, frame.kind) {
				return
			}
			codes[frame.stream / 2] = h2w_code(frame)
		}
		// REFUSED_STREAM
		testing.expect_value(t, codes[0], u32(7))
		testing.expect_value(t, codes[1], u32(7))
		testing.expect_value(t, sync.atomic_load(&state.handled), 0)

		clear(&wire)
		h2w_get(&wire, 5, "/")
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		answered := false
		for !answered {
			frame, ok := h2w_next(peer, true)
			if !ok || frame.kind == 7 {
				break
			}
			answered = frame.kind == 1 && frame.stream == 5 && h2w_status(frame) == 200
		}
		testing.expect(t, answered, "the connection did not serve a request after the refusals")
	})
}

// Only a 2xx answer opens an RFC 8441 tunnel. A handler that returns an
// upgrade with another status, or a bare 101 on an ordinary stream, has no
// HTTP/2 representation and is answered 501.
@(test)
h2_upgrades_without_a_2xx_tunnel_are_answered_501 :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		decoder: H2W_Decoder
		h2w_decoder_init(&decoder)
		defer h2w_decoder_destroy(&decoder)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(
			&wire,
			1,
			false,
			{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/redirect-tunnel"}},
		)
		h2w_get(&wire, 3, "/switch")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		statuses: [2]string
		ended: [2]bool
		for !ended[0] || !ended[1] {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before both answers") {
				return
			}
			if frame.stream != 1 && frame.stream != 3 {
				continue
			}
			index := frame.stream / 2
			if !testing.expectf(t, frame.kind != 3, "stream %d was reset instead of answered", frame.stream) {
				return
			}
			if frame.kind == 1 {
				fields, decoded := h2w_decode(&decoder, frame)
				if !testing.expect(t, decoded, "undecodable response field section") {
					return
				}
				// The decoder's next section overwrites this one's strings.
				if status, found := h2w_field(fields, ":status"); found && statuses[index] == "" {
					statuses[index] = strings.clone(status, context.temp_allocator)
				}
			}
			ended[index] ||= frame.kind <= 1 && frame.flags & 1 != 0
		}
		testing.expect_value(t, statuses[0], "501")
		testing.expect_value(t, statuses[1], "501")
	})
}

// A response that asks to close the connection ends it gracefully over
// HTTP/2 with GOAWAY(NO_ERROR), and a request the client sends afterwards is
// not processed. The client learns that it may send it again: the final GOAWAY
// names an earlier stream, or, when the request arrived before that GOAWAY, the
// stream is reset with REFUSED_STREAM.
@(test)
h2_close_connection_response_sends_goaway :: proc(t: ^testing.T) {
	// The final GOAWAY follows the peer's PING acknowledgement, which a
	// starved test thread can delay past the fixture's one-second bound.
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/close")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		// The final GOAWAY names the last stream processed. The server may
		// write it before the last frame of the response that asked for it.
		goaways, last := 0, max(u32)
		ended := false
		for !ended {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok, "connection ended before the response") {
				return
			}
			testing.expect(t, frame.kind != 3, "the closing response was reset")
			if frame.kind == 7 && len(frame.payload) >= 8 {
				goaways += 1
				last = (u32(frame.payload[0]) << 24 | u32(frame.payload[1]) << 16 | u32(frame.payload[2]) << 8 | u32(frame.payload[3])) & 0x7fffffff
				testing.expect_value(t, h2w_code(frame), u32(0))
			}
			ended = frame.stream == 1 && frame.kind <= 1 && frame.flags & 1 != 0
		}
		clear(&wire)
		h2w_get(&wire, 3, "/")
		_ = h2w_send(peer, wire[:])
		refused := false
		for {
			frame, ok := h2w_next(peer, true)
			if !ok {
				break
			}
			if !testing.expect(t, !(frame.kind == 1 && frame.stream == 3), "a request after the closing response was served") {
				return
			}
			if frame.kind == 3 && frame.stream == 3 {
				refused = h2w_code(frame) == u32(h2.Error_Code.Refused_Stream)
			}
			if frame.kind == 7 && len(frame.payload) >= 8 {
				goaways += 1
				last = (u32(frame.payload[0]) << 24 | u32(frame.payload[1]) << 16 | u32(frame.payload[2]) << 8 | u32(frame.payload[3])) & 0x7fffffff
				testing.expect_value(t, h2w_code(frame), u32(0))
			}
		}
		testing.expect(t, goaways > 0, "no GOAWAY after a response that closes the connection")
		testing.expectf(t, last == 1 || last == 3 && refused, "the final GOAWAY names stream %d, and stream 3 was not refused", last)
		testing.expect_value(t, sync.atomic_load(&state.handled), 1)
	})
}

// After its final GOAWAY the server keeps the connection open for the peer to
// close. Closing at once resets a connection whose peer has sent anything the
// server did not read, and the reset takes the unread GOAWAY with it: the
// test above then never saw which stream was the last one processed.
@(test)
h2_connection_waits_for_the_peer_after_its_final_goaway :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/close")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		// The final GOAWAY names stream 1; the one before it names every stream.
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok, "connection ended before the final GOAWAY") {
				return
			}
			if frame.kind == 7 && len(frame.payload) >= 8 && frame.payload[0] & 0x7f == 0 && frame.payload[3] == 1 {
				break
			}
		}
		final := time.tick_now()
		for {
			if _, ok := h2w_next(peer, true); !ok {
				break
			}
		}
		// The peer never closed, so the server waited out H2_LINGER. A machine
		// under load only makes this longer.
		waited := time.tick_since(final)
		testing.expectf(t, waited >= H2_LINGER / 2, "the server closed %v after its final GOAWAY", waited)
	})
}

// A connection error ends the connection with a GOAWAY that names it, and the
// peer is owed that frame as much as the one that ends a shutdown. A client
// with requests under way is still sending when the error happens. The server
// used to close as soon as the GOAWAY was written: what the client sent next
// met a closed socket, and the reset that answered it took the unread GOAWAY
// along. The server now waits for the peer here too, and serves nothing while
// it waits.
@(test)
h2_connection_error_goaway_reaches_a_peer_that_keeps_sending :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		// DATA on stream 0 is a connection error (RFC 9113 section 6.1).
		h2w_frame(&wire, 0, 0, 0, []u8{'x'})
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		// The peer reads nothing yet. Once the server has had the time to
		// write its GOAWAY the peer sends a request, and leaves a reset the
		// time to come back before it reads.
		time.sleep(100 * time.Millisecond)
		clear(&wire)
		h2w_get(&wire, 1, "/")
		_ = h2w_send(peer, wire[:])
		time.sleep(100 * time.Millisecond)
		code := -1
		for code < 0 {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.kind == 7 {
				code = int(h2w_code(frame))
			}
		}
		if !testing.expectf(t, code == 1, "the peer read %d, not GOAWAY(PROTOCOL_ERROR)", code) {
			return
		}
		// The peer never closes: the server does, a bounded wait later.
		final := time.tick_now()
		for {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			testing.expect(t, frame.stream != 1, "a request sent after the connection error was answered")
		}
		testing.expect(t, time.tick_since(final) < H2W_PATIENCE / 2, "a connection that failed was never closed")
		testing.expect_value(t, sync.atomic_load(&state.handled), 0)
	})
}

// The wait is for the peer to read the GOAWAY, not for the requests the
// connection had under way: those end when the connection fails, a whole wait
// before it closes.
@(test)
h2_connection_error_ends_its_requests_before_the_wait :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/watched")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		for started := time.tick_now(); sync.atomic_load(&state.handled) == 0; {
			if !testing.expect(t, time.tick_since(started) < H2W_PATIENCE / 2, "the request was never handled") {
				return
			}
			time.sleep(time.Millisecond)
		}
		clear(&wire)
		h2w_frame(&wire, 0, 0, 0, []u8{'x'})
		_ = h2w_send(peer, wire[:])
		// The peer never closes, so the server waits H2_LINGER out.
		for {
			if _, ok := h2w_next(peer); !ok {
				break
			}
		}
		closed := time.tick_now()._nsec
		dropped := sync.atomic_load(&state.dropped)
		if testing.expect(t, dropped != 0, "the request of a connection that failed was never given up") {
			ahead := time.Duration(closed - dropped)
			testing.expectf(t, ahead >= H2_LINGER / 2, "the request ended %v before its connection closed", ahead)
		}
	})
}

// The wait ends when the peer closes. A peer that has read the GOAWAY and
// gone holds no connection of the server for the rest of H2_LINGER.
@(test)
h2_connection_error_wait_ends_when_the_peer_closes :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_frame(&wire, 0, 0, 0, []u8{'x'})
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		for {
			frame, ok := h2w_next(peer)
			if !testing.expect(t, ok, "connection ended before its GOAWAY") {
				return
			}
			if frame.kind == 7 {
				break
			}
		}
		capacity, _ := server_capacity(&state.control)
		testing.expect_value(t, capacity.active, 1)
		_ = tls.abort(&peer.conn)
		closed := time.tick_now()
		for {
			capacity, _ = server_capacity(&state.control)
			if capacity.active == 0 {
				break
			}
			if !testing.expect(t, time.tick_since(closed) < H2W_PATIENCE / 2, "the connection of a peer that closed was never given up") {
				return
			}
			time.sleep(time.Millisecond)
		}
		// Without the peer's close the server would have waited H2_LINGER
		// from its GOAWAY, which the peer has only just read.
		kept := time.tick_since(closed)
		testing.expectf(t, kept < H2_LINGER * 3 / 4, "the server kept the connection %v after its peer had closed", kept)
	})
}

// Request trailers (RFC 9113 section 8.1) reach the handler beside the body.
@(test)
h2_request_trailers_reach_the_handler :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(&wire, 1, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/trailer-echo"}})
		h2w_frame(&wire, 0, 0, 1, transmute([]u8)string("payload"))
		h2w_headers(&wire, 1, true, {{"x-checksum", "c0ffee"}})
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		body: [dynamic]u8
		defer delete(body)
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the response") {
				return
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a request with trailers was reset") {
				return
			}
			if frame.kind == 0 {
				append(&body, ..frame.payload)
			}
			if frame.kind <= 1 && frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect_value(t, string(body[:]), "c0ffee")
	})
}

// RFC 9113 section 8.1.1: a request whose DATA does not add up to its
// content-length is malformed, a stream error of type PROTOCOL_ERROR. The
// handler never sees the short body, and the connection goes on serving.
@(test)
h2_body_shorter_than_its_content_length_is_malformed :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(
			&wire,
			1,
			false,
			{{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}, {"content-length", "10"}},
		)
		h2w_frame(&wire, 0, 0x1, 1, transmute([]u8)string("short"))
		h2w_get(&wire, 3, "/")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		reset, served := false, false
		for !served {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "the connection ended over one malformed request") {
				return
			}
			if frame.stream == 1 {
				testing.expect(t, frame.kind != 0, "a malformed request was answered with content")
				if frame.kind == 3 {
					reset = true
					testing.expect_value(t, h2w_code(frame), u32(1))
				}
			}
			served = frame.stream == 3 && frame.kind <= 1 && frame.flags & 1 != 0
		}
		testing.expect(t, reset, "the malformed request was not reset")
		testing.expect_value(t, sync.atomic_load(&state.echoed), 0)
	})
}

// The field section limit counts every field, pseudo-header fields included:
// REQUEST_HEADER_COUNT_LIMIT fields are served and one more is refused
// without reaching the handler, on a connection that goes on serving.
@(test)
h2_field_section_limit_boundary :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		request :: proc(wire: ^[dynamic]u8, stream: u32, regular: int) {
			fields := make([dynamic][2]string, context.temp_allocator)
			append(&fields, [2]string{":method", "GET"}, [2]string{":scheme", "https"}, [2]string{":authority", "localhost"}, [2]string{":path", "/"})
			for _ in 0 ..< regular {
				append(&fields, [2]string{"x-filler", "v"})
			}
			h2w_headers(wire, stream, true, fields[:])
		}
		wire: [dynamic]u8
		defer delete(wire)
		request(&wire, 1, REQUEST_HEADER_COUNT_LIMIT - 4)
		request(&wire, 3, REQUEST_HEADER_COUNT_LIMIT - 3)
		h2w_get(&wire, 5, "/")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		status: [3]int
		refused, served := false, false
		for !served {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "the connection ended over one oversized field section") {
				return
			}
			if frame.stream == 0 || frame.stream > 5 {
				continue
			}
			if frame.kind == 1 {
				status[frame.stream / 2] = h2w_status(frame)
			}
			if frame.stream == 3 && frame.kind == 3 {
				refused = true
			}
			served = frame.stream == 5 && frame.kind <= 1 && frame.flags & 1 != 0
		}
		testing.expect_value(t, status[0], 200)
		testing.expect(t, refused || status[1] != 200 && status[1] != -1, "a field section over the limit was served")
		testing.expect_value(t, status[2], 200)
		testing.expect_value(t, sync.atomic_load(&state.handled), 2)
	})
}

// A body goes out in full DATA frames: every frame but the last carries
// H2_FRAME_BYTES, the SETTINGS_MAX_FRAME_SIZE of a peer that did not raise
// it. Small frames cost a write and a TLS record each, and once made a
// download seventy times slower than over HTTP/1.1.
@(test)
h2_bodies_are_sent_in_full_frames :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle     = H2W_PATIENCE,
		response = H2W_PATIENCE - time.Second,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		BODY :: 4 * 1024 * 1024
		wire: [dynamic]u8
		defer delete(wire)
		// The peer grants all the credit at once: SETTINGS_INITIAL_WINDOW_SIZE
		// for the stream and a WINDOW_UPDATE for the connection.
		h2w_frame(&wire, 8, 0, 0, []u8{0x7f, 0xff, 0, 0})
		h2w_get(&wire, 1, "/blob")
		if !testing.expect(t, h2w_preface(peer, []u8{0, 4, 0x7f, 0xff, 0xff, 0xff}) && h2w_send(peer, wire[:])) {
			return
		}
		frames, total, short := 0, 0, 0
		for {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "connection ended before the body") {
				return
			}
			if frame.stream != 1 || frame.kind != 0 {
				continue
			}
			// The stream may end on an empty frame of its own; it is not counted.
			if len(frame.payload) > 0 {
				frames += 1
				total += len(frame.payload)
				if len(frame.payload) < H2_FRAME_BYTES {
					short += 1
				}
			}
			testing.expect(t, len(frame.payload) <= H2_FRAME_BYTES, "a DATA frame larger than the peer's SETTINGS_MAX_FRAME_SIZE")
			if frame.flags & 1 != 0 {
				break
			}
		}
		testing.expect_value(t, total, BODY)
		testing.expect_value(t, frames, (BODY + H2_FRAME_BYTES - 1) / H2_FRAME_BYTES)
		testing.expect(t, short <= 1, "more than the last frame was short")
	})
}
