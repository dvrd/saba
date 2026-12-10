package saba_core

import "shared:async/tls"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import async "shared:async"
import h2 "shared:async/http/v2"

// Loopback wire regressions for the HTTP/2 owner: one real TLS listener and a
// hand-framed peer, so deadlines, flow control and resets are exercised end to end.
H2W_IDLE :: 300 * time.Millisecond
H2W_RESPONSE :: time.Second
H2W_PATIENCE :: 6 * time.Second

H2W_Server :: struct {
	config:  Server,
	control: Server_Control,
	tls:     TLS_Config,
	ok:      bool,
	handled: int,
	echoed:  int,
	limit:   int,
	// Nonzero replaces the default body timeout; observed turns on observability.
	body:     time.Duration,
	observed: bool,
	// Nonzero replaces H2W_IDLE, for tests that are not about the idle
	// timeout: a peer starved on a loaded machine must not lose its connection.
	idle:     time.Duration,
	// Nonzero replaces the header timeout, which a connection's first read
	// waits out before it takes a turn by itself.
	header:   time.Duration,
	// Nonzero replaces the bytes one request may hold (operation_limits).
	operation: int,
	// Nonzero replaces the receive window the server advertises.
	window:    int,
	// Nonzero replaces H2W_RESPONSE, which also bounds how long a closing
	// connection waits for the peer to acknowledge its GOAWAY.
	response: time.Duration,
	// The connection that served /refuse over an ordinary HTTP/2 stream.
	refused:  ^Connection_Task,
	// The connection that served the last request of an HTTP/2 stream.
	parent:   ^Connection_Task,
	// /later answers once this gate is opened.
	gate:     Waiting_Gate,
	// When the request held by /watched was given up, as a tick; zero until then.
	dropped:  i64,
}

H2W_Frame :: struct {
	kind, flags: u8,
	stream:      u32,
	payload:     []u8,
}

H2W_Peer :: struct {
	conn:    tls.Conn,
	storage: [16384 + 9]u8,
}

h2w_hold :: proc(_: rawptr, _: ^Deferred_IO) -> (Response, Deferred_Step) {
	return {}, .Waiting
}

h2w_dropped :: proc(data: rawptr) {
	sync.atomic_store(&(cast(^H2W_Server)data).dropped, time.tick_now()._nsec)
}

h2w_tunnel :: proc(data: rawptr, io: ^Upgrade_IO) -> async.Resume_Result {
	state := cast(^H2W_Server)data
	buffer: [64]u8

	for {
		n, error := upgrade_read(io, buffer[:], {})
		if error == .Pending {
			return .Waiting
		}
		if error != nil || n == 0 {
			return .Done
		}
		written, _ := upgrade_write(io, buffer[:n], {})
		sync.atomic_add(&state.echoed, written)
	}
}

// A tunnel whose application ends at once and reads nothing.
h2w_deaf :: proc(_: rawptr, _: ^Upgrade_IO) -> async.Resume_Result {
	return .Done
}

// A tunnel whose application reads one octet of what its peer sent and ends.
h2w_hasty :: proc(_: rawptr, io: ^Upgrade_IO) -> async.Resume_Result {
	first: [1]u8
	if _, error := upgrade_read(io, first[:], {}); error == .Pending {
		return .Waiting
	}
	return .Done
}

h2w_handler :: proc(data: rawptr, conn: ^Connection, request: ^Request) -> Response {
	state := cast(^H2W_Server)data
	sync.atomic_add(&state.handled, 1)
	if conn != nil && conn._task != nil && conn._task.http2_request != nil {
		sync.atomic_store(&state.parent, conn._task.http2_request.parent)
	}
	if strings.has_prefix(request.path, "/pattern/") {
		return h2o_pattern_response(request)
	}

	switch request.path {
	case "/hold":
		return {deferred = {poll = h2w_hold, drop = proc(_: rawptr) {}, timeout = 3 * time.Second}}
	case "/watched":
		return {deferred = {data = state, poll = h2w_hold, drop = h2w_dropped, timeout = H2W_PATIENCE - time.Second}}
	case "/later":
		return waiting_later(&state.gate, H2W_PATIENCE - time.Second)
	case "/yields":
		return waiting_yields()
	case "/waits":
		return stream_wait_probe_response(&h2_stream_wait_probe)
	case "/default":
		return rm_default(conn)
	case "/refuse":
		if conn != nil && conn._task != nil && conn._task.http2_request != nil {
			sync.atomic_store(&state.refused, conn._task.http2_request.parent)
		}
		return {status = .OK, body = transmute([]u8)string("an ordinary body the peer never grants credit for")}
	case "/tunnel":
		return {status = .OK, upgrade = {data = state, resume = h2w_tunnel, drop = proc(_: rawptr) {}}}
	case "/hasty":
		return {status = .OK, upgrade = {data = state, resume = h2w_hasty, drop = proc(_: rawptr) {}}}
	case "/deaf":
		return {status = .OK, upgrade = {data = state, resume = h2w_deaf, drop = proc(_: rawptr) {}}}
	case "/many":
		headers := make([]Header, 100, request.allocator)
		for &header in headers {
			header = {"x-filler", "value"}
		}
		return {status = .OK, headers = headers, body = transmute([]u8)string("many")}
	case "/huge":
		headers := make([]Header, 400, request.allocator)
		for &header in headers {
			header = {"x-filler", "value"}
		}
		return {status = .OK, headers = headers, body = transmute([]u8)string("huge")}
	case "/trailers":
		trailers := make([]Header, 1, request.allocator)
		trailers[0] = {"grpc-status", "0"}
		return {status = .OK, body = transmute([]u8)string("body"), trailers = trailers}
	case "/illegal-trailers":
		trailers := make([]Header, 2, request.allocator)
		trailers[0] = {"x-good", "kept only if section is valid"}
		trailers[1] = {"x-bad", "bad\nvalue"}
		return {status = .OK, body = transmute([]u8)string("body"), trailers = trailers}
	case "/forbidden-trailers":
		trailers := make([]Header, 5, request.allocator)
		trailers[0] = {"Set-Cookie", "session=1"}
		trailers[1] = {"grpc-status", "0"}
		trailers[2] = {"Authorization", "Bearer x"}
		trailers[3] = {"Cache-Control", "no-store"}
		trailers[4] = {"Content-Type", "text/plain"}
		return {status = .OK, body = transmute([]u8)string("body"), trailers = trailers}
	case "/blob":
		return {status = .OK, body = make([]u8, 4 * 1024 * 1024, request.allocator)}
	case "/echo":
		return {status = .OK, body = request.body}
	case "/length":
		return {status = .OK, body = transmute([]u8)fmt.aprintf("%d", len(request.body), allocator = request.allocator)}
	case "/empty":
		return {status = .No_Content}
	case "/close":
		return {status = .OK, body = transmute([]u8)string("bye"), close_connection = true}
	case "/switch":
		return {status = .Switching_Protocols}
	case "/hop":
		headers := make([]Header, 5, request.allocator)
		headers[0] = {"Connection", "close"}
		headers[1] = {"Keep-Alive", "timeout=5"}
		headers[2] = {"Transfer-Encoding", "chunked"}
		headers[3] = {"Upgrade", "h2c"}
		headers[4] = {"X-Kept", "yes"}
		return {status = .OK, headers = headers, body = transmute([]u8)string("hop")}
	case "/hop-stream":
		headers := make([]Header, 5, request.allocator)
		headers[0] = {"Connection", "close"}
		headers[1] = {"Keep-Alive", "timeout=5"}
		headers[2] = {"Transfer-Encoding", "chunked"}
		headers[3] = {"Upgrade", "h2c"}
		headers[4] = {"X-Kept", "yes"}
		return {
			status = .OK,
			headers = headers,
			stream = {data = new(bool, request.allocator), next = h2w_hop_stream_next, content_length = 10},
		}
	case "/cookie":
		headers := make([]Header, 3, request.allocator)
		headers[0] = {"Set-Cookie", "session=abc; HttpOnly"}
		headers[1] = {"Authorization", "Bearer token"}
		headers[2] = {"X-Plain", "yes"}
		return {status = .OK, headers = headers, body = transmute([]u8)string("ok")}
	case "/redirect-tunnel":
		return {status = .Found, upgrade = {data = state, resume = h2w_tunnel, drop = proc(_: rawptr) {}}}
	case "/trailer-echo":
		for trailer in request.trailers {
			if trailer.name == "x-checksum" {
				return {status = .OK, body = transmute([]u8)trailer.value}
			}
		}
		return {status = .OK, body = transmute([]u8)string("no trailer")}
	}

	return {status = .OK, body = transmute([]u8)string("ok")}
}

// Writes "hop-stream" once, then ends. data points at a bool in the request heap.
h2w_hop_stream_next :: proc(data: rawptr, io: ^Stream_IO) -> Stream_Step {
	sent := cast(^bool)data
	if sent^ {
		return .Done
	}
	sent^ = true
	chunk, error := async.owned_copy_bounded(transmute([]u8)string("hop-stream"), 10, io.backing_allocator)
	if error != nil {
		return .Failed
	}
	if stream_submit(io, &chunk) != .Accepted {
		async.owned_destroy(&chunk)
		return .Failed
	}
	return .Chunk
}

h2w_body_limit :: proc(request: ^Request) -> int {
	return 64 * 1024 * 1024
}

h2w_run :: proc(t: ^testing.T, state: ^H2W_Server, exchange: proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer)) {
	testing.set_fail_timeout(t, 40 * time.Second)
	certificate := #load("../../tests/fixtures/tls/localhost.pem")
	cert, created := tls.certificate_from_pem(certificate, #load("../../tests/fixtures/tls/rsa2048.pem"), context.allocator)
	assert(created == nil)
	defer tls.certificate_destroy(cert)
	slot := [1]^tls.Certificate{cert}
	roots: tls.Cert_Pool
	added, failure := tls.cert_pool_parse(&roots, certificate)
	assert(added && failure == nil)
	defer tls.cert_pool_destroy(&roots)
	state.tls = {
		certificates = slot[:],
	}
	defer state.tls = {}
	state.config = {
		address = "127.0.0.1",
		workers = 1,
		handler = h2w_handler,
		handler_data = state,
		control = &state.control,
		tls = &state.tls,
		timeouts = {header = 2 * time.Second, body = time.Second, response = H2W_RESPONSE, idle = H2W_IDLE},
	}
	if state.limit != 0 {
		state.config.request_body_limit = h2w_body_limit
	}
	if state.body != 0 {
		state.config.timeouts.body = state.body
	}
	if state.idle != 0 {
		state.config.timeouts.idle = state.idle
	}
	if state.header != 0 {
		state.config.timeouts.header = state.header
	}
	if state.operation != 0 {
		state.config.resources.operation_limits = async.Budget_Limits{u64(state.operation), 1, 1}
	}
	state.config.http2.receive_window_bytes = state.window
	if state.response != 0 {
		state.config.timeouts.response = state.response
	}
	state.config.observability.enabled = state.observed

	worker := thread.create_and_start_with_poly_data(state, proc(s: ^H2W_Server) {s.ok = serve(s.config)})
	assert(worker != nil)
	defer {
		stop_server(&state.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, state.ok)
	}
	// A startup bound only: generous, since a loaded machine can take seconds
	// to start serve, and nothing here measures it.
	until := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server_ready(&state.control) && time.tick_diff(time.tick_now(), until) > 0 {
		thread.yield()
	}
	endpoint, ready := server_endpoint(&state.control)
	if !testing.expect(t, ready && endpoint.port > 0, "server did not publish a loopback endpoint") {
		return
	}

	peer := new(H2W_Peer)
	defer free(peer)
	dialed := tls.dial(
		&peer.conn,
		"127.0.0.1",
		endpoint.port,
		{
			server_name = "localhost",
			root_cas = roots.roots[:roots.count],
			next_protos = {"h2"},
			handshake_timeout = 5 * time.Second,
		},
	)
	if !testing.expect(t, dialed == nil, "TLS dial failed") {
		return
	}
	defer _ = tls.abort(&peer.conn)
	assert(tls.set_deadline(&peer.conn, time.time_add(time.now(), H2W_PATIENCE)) == nil)
	exchange(t, state, peer)
	waiting_gate_close(&state.gate)
}

h2w_send :: proc(peer: ^H2W_Peer, bytes: []u8) -> bool {
	n, error := tls.write(&peer.conn, bytes)
	return error == nil && n == len(bytes)
}

h2w_frame :: proc(out: ^[dynamic]u8, kind, flags: u8, stream: u32, payload: []u8) {
	size := len(payload)
	append(out, u8(size >> 16), u8(size >> 8), u8(size), kind, flags)
	append(out, u8(stream >> 24), u8(stream >> 16), u8(stream >> 8), u8(stream))
	append(out, ..payload)
}

// Literal header fields without indexing and without Huffman coding.
h2w_fields :: proc(out: ^[dynamic]u8, fields: [][2]string) {
	for field in fields {
		assert(len(field[0]) < 127 && len(field[1]) < 127)
		append(out, 0, u8(len(field[0])))
		append(out, field[0])
		append(out, u8(len(field[1])))
		append(out, field[1])
	}
}

h2w_headers :: proc(out: ^[dynamic]u8, stream: u32, end_stream: bool, fields: [][2]string) {
	block: [dynamic]u8
	defer delete(block)
	h2w_fields(&block, fields)
	h2w_frame(out, 1, 0x4 | (0x1 if end_stream else 0), stream, block[:])
}

h2w_get :: proc(out: ^[dynamic]u8, stream: u32, path: string) {
	h2w_headers(out, stream, true, {{":method", "GET"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", path}})
}

h2w_preface :: proc(peer: ^H2W_Peer, settings: []u8 = nil) -> bool {
	wire: [dynamic]u8
	defer delete(wire)
	append(&wire, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
	h2w_frame(&wire, 4, 0, 0, settings)
	return h2w_send(peer, wire[:])
}

h2w_read_exact :: proc(peer: ^H2W_Peer, bytes: []u8) -> bool {
	for at := 0; at < len(bytes); {
		n, error := tls.read(&peer.conn, bytes[at:])
		if error != nil || n == 0 {
			return false
		}
		at += n
	}
	return true
}

// Blocks for the next frame; false is end of connection or the peer deadline.
// SETTINGS are acknowledged here. PING is left unanswered unless asked.
h2w_next :: proc(peer: ^H2W_Peer, answer_ping := false) -> (H2W_Frame, bool) {
	header := peer.storage[:9]
	if !h2w_read_exact(peer, header) {
		return {}, false
	}
	size := int(header[0]) << 16 | int(header[1]) << 8 | int(header[2])
	frame := H2W_Frame {
		kind   = header[3],
		flags  = header[4],
		stream = (u32(header[5]) << 24 | u32(header[6]) << 16 | u32(header[7]) << 8 | u32(header[8])) & 0x7fffffff,
	}
	if size > len(peer.storage) - 9 || !h2w_read_exact(peer, peer.storage[9:][:size]) {
		return {}, false
	}
	frame.payload = peer.storage[9:][:size]
	reply: [dynamic]u8
	defer delete(reply)
	if frame.kind == 4 && frame.flags & 1 == 0 {
		h2w_frame(&reply, 4, 1, 0, nil)
	}
	if answer_ping && frame.kind == 6 && frame.flags & 1 == 0 {
		h2w_frame(&reply, 6, 1, 0, frame.payload)
	}
	if len(reply) > 0 {
		_ = h2w_send(peer, reply[:])
	}
	return frame, true
}

h2w_code :: proc(frame: H2W_Frame) -> u32 {
	payload := frame.payload
	if frame.kind == 7 && len(payload) >= 8 {
		return u32(payload[4]) << 24 | u32(payload[5]) << 16 | u32(payload[6]) << 8 | u32(payload[7])
	}
	if frame.kind == 3 && len(payload) >= 4 {
		return u32(payload[0]) << 24 | u32(payload[1]) << 16 | u32(payload[2]) << 8 | u32(payload[3])
	}
	return 0
}

// Static-table statuses are one indexed octet; anything else is reported as 0.
h2w_status :: proc(frame: H2W_Frame) -> int {
	if frame.kind != 1 || len(frame.payload) == 0 {
		return -1
	}
	switch frame.payload[0] {
	case 0x88:
		return 200
	case 0x8c:
		return 400
	case 0x8e:
		return 500
	}
	return 0
}

// An idle connection used to be handed its already expired idle deadline as
// the transport budget: GOAWAY never left, the socket never closed and the
// owner task spun. It must now announce GOAWAY and close within the bound.
@(test)
h2_idle_connection_sends_goaway_and_closes :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		started := time.tick_now()
		if !testing.expect(t, h2w_preface(peer)) {
			return
		}
		goaway := false
		for {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.kind == 7 {
				goaway = true
				testing.expect_value(t, h2w_code(frame), u32(0))
			}
		}
		elapsed := time.tick_since(started)
		testing.expect(t, goaway, "idle connection closed without GOAWAY, or never closed")
		testing.expect(t, elapsed >= H2W_IDLE, "closed before the idle timeout")
		testing.expect(t, elapsed < H2W_IDLE + H2W_RESPONSE + 2 * time.Second, "idle connection was not closed in time")
	})
}

// With a stream open past the idle deadline the owner stopped reading: a new
// request on the same connection was never dispatched.
@(test)
h2_connection_keeps_reading_while_a_stream_outlives_the_idle_timeout :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/hold")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		time.sleep(3 * H2W_IDLE)
		clear(&wire)
		h2w_get(&wire, 3, "/")
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		started := time.tick_now()
		answered := false
		for !answered {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.stream == 3 && frame.kind == 1 {
				testing.expect_value(t, h2w_status(frame), 200)
				answered = true
			}
		}
		testing.expect(t, answered, "request sent after the idle deadline was never answered")
		testing.expect(t, time.tick_since(started) < 2 * time.Second)
		testing.expect_value(t, sync.atomic_load(&state.handled), 2)
	})
}

// An extended CONNECT answered with an ordinary response, to a peer granting
// no flow-control credit, kept the connection open and spinning forever. The
// body must stay unsent and the connection must still close on time.
@(test)
h2_credit_starved_refused_tunnel_does_not_pin_the_connection :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(
			&wire,
			1,
			false,
			{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/refuse"}},
		)
		// SETTINGS_INITIAL_WINDOW_SIZE = 0
		if !testing.expect(t, h2w_preface(peer, []u8{0, 4, 0, 0, 0, 0}) && h2w_send(peer, wire[:])) {
			return
		}
		started := time.tick_now()
		answered, goaway := false, false
		for {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			answered ||= frame.kind == 1 && frame.stream == 1
			goaway ||= frame.kind == 7
			testing.expect(t, frame.kind != 0 || len(frame.payload) == 0, "body sent without flow-control credit")
		}
		testing.expect(t, answered, "refused tunnel was never answered")
		testing.expect(t, goaway, "connection with a credit-starved stream never closed")
		testing.expect(t, time.tick_since(started) < 2 * H2W_RESPONSE + H2W_IDLE + 2 * time.Second)
	})
}

// A burst of small DATA frames used to reset a tunnel that had not read yet.
// They wait in the stream's buffer until the tunnel reads them.
@(test)
h2_tunnel_burst_of_small_data_frames_is_backpressured_not_reset :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		FRAMES :: 3 * H2_BODY_CHUNKS
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(
			&wire,
			1,
			false,
			{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/tunnel"}},
		)
		for i in 0 ..< FRAMES {
			h2w_frame(&wire, 0, 0, 1, []u8{u8('a' + i)})
		}
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		echoed: [FRAMES]u8
		count := 0
		for count < FRAMES {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if !testing.expect(t, frame.kind != 3, "tunnel was reset by a burst of small DATA frames") {
				return
			}
			if frame.kind == 0 && frame.stream == 1 {
				count += copy(echoed[count:], frame.payload)
			}
		}
		if testing.expect_value(t, count, FRAMES) {
			for byte, i in echoed {
				testing.expect_value(t, byte, u8('a' + i))
			}
		}
	})
}

// A tunnel that ends without reading all its peer sent gives the rest up with
// its stream. Here the application takes one octet and ends, and the peer has
// ended its side already, so nothing more arrives that could clear the
// stream: one that kept its data could not be given back to the connection,
// which has room for twice its stream allowance and no more.
@(test)
h2_tunnel_that_ends_with_unread_data_frees_its_stream :: proc(t: ^testing.T) {
	h2w_short_tunnels(t, "/hasty")
}

// The same for a tunnel that has ended before its peer's data is taken in:
// the data then belongs to no reader at all.
@(test)
h2_data_for_a_tunnel_that_has_ended_frees_its_stream :: proc(t: ^testing.T) {
	h2w_short_tunnels(t, "/deaf")
}

// Opens more tunnels than a connection has room for streams, one after the
// other. Each carries data and the end of the peer's side with its request.
h2w_short_tunnels :: proc(t: ^testing.T, $PATH: string) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		if !testing.expect(t, h2w_preface(peer)) {
			return
		}
		wire: [dynamic]u8
		defer delete(wire)
		TUNNELS :: 3 * H2_DEFAULT_STREAMS
		for i in 0 ..< TUNNELS {
			stream := u32(2 * i + 1)
			clear(&wire)
			h2w_headers(
				&wire,
				stream,
				false,
				{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", PATH}},
			)
			h2w_frame(&wire, 0, 1, stream, []u8{'u', 'n', 'r', 'e', 'a', 'd'})
			if !testing.expect(t, h2w_send(peer, wire[:])) {
				return
			}
			accepted := false
			for {
				frame, ok := h2w_next(peer, true)
				if !testing.expectf(t, ok, "tunnel %d of %d was never answered", i + 1, TUNNELS) {
					return
				}
				if frame.stream != stream {
					continue
				}
				if !testing.expectf(t, frame.kind != 3 || accepted, "tunnel %d of %d was refused with %d", i + 1, TUNNELS, h2w_code(frame)) {
					return
				}
				accepted ||= frame.kind == 1
				// The server's side of the tunnel is over.
				if frame.kind == 3 || frame.kind == 0 && frame.flags & 1 != 0 {
					break
				}
			}
		}
	})
}

// CVE-2023-44487: HEADERS immediately followed by RST_STREAM ran the handler
// for every pair with no limit. The connection now ends with ENHANCE_YOUR_CALM.
@(test)
h2_rapid_reset_ends_the_connection_with_enhance_your_calm :: proc(t: ^testing.T) {
	state := H2W_Server {
		idle = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		if !testing.expect(t, h2w_preface(peer)) {
			return
		}
		// Twice the allowance in one go, as an attacker sends it: the peer
		// reads nothing in between and waits for nothing.
		PAIRS :: 2 * H2_RESET_BURST
		wire: [dynamic]u8
		defer delete(wire)
		for i in 0 ..< PAIRS {
			stream := u32(2 * i + 1)
			h2w_get(&wire, stream, "/")
			h2w_frame(&wire, 3, 0, stream, []u8{0, 0, 0, 8})
		}
		started := time.tick_now()
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		// The server ends the connection with most of the burst still unread,
		// and its GOAWAY has to reach the peer all the same.
		code, last := -1, 0
		for code < 0 {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.kind == 7 && len(frame.payload) >= 8 {
				code = int(h2w_code(frame))
				payload := frame.payload
				last = int(payload[0] & 0x7f) << 24 | int(payload[1]) << 16 | int(payload[2]) << 8 | int(payload[3])
			}
		}
		if !testing.expectf(t, code == 11, "rapid reset was answered with %d, not GOAWAY(ENHANCE_YOUR_CALM)", code) {
			return
		}
		// A reset spends a token and a second gives fifty back: the handler
		// ran for the allowance, not for the burst. The GOAWAY names every
		// stream that was served, so the peer knows what it may send again.
		#assert(PAIRS > H2_RESET_BURST + 1 + 2 * H2_RESET_REFILL)
		seconds := int(time.tick_since(started) / time.Second) + 2
		handled := sync.atomic_load(&state.handled)
		testing.expectf(
			t,
			handled <= H2_RESET_BURST + 1 + H2_RESET_REFILL * seconds,
			"the handler ran for %d of %d reset streams",
			handled,
			PAIRS,
		)
		testing.expectf(t, handled <= (last + 1) / 2, "%d requests were handled, and the GOAWAY names stream %d as the last", handled, last)
	})
}

// Ordinary cancellation stays inside the allowance: a burst is tolerated and
// idle seconds restore it, never above the burst.
@(test)
h2_reset_allowance_refills_and_tolerates_ordinary_cancellation :: proc(t: ^testing.T) {
	session: HTTP2_Session
	limits := h2_make_limits(8)
	testing.expect_value(t, limits.unproductive_frames, H2_RESET_BURST)
	if !testing.expect(
		t,
		h2.connection_init(&session.engine, {role = .Server, limits = limits}, {max_stream_capacity = 16}, context.allocator) == nil,
	) {
		return
	}
	defer h2.connection_destroy(&session.engine)
	left :: proc(session: ^HTTP2_Session) -> int {
		stats, _ := h2.connection_stats(&session.engine)
		return stats.unproductive_left
	}

	// Spend the whole burst with PRIORITY frames after the client preface.
	wire: [dynamic]u8
	defer delete(wire)
	append(&wire, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
	h2w_frame(&wire, 4, 0, 0, nil)
	for _ in 0 ..< H2_RESET_BURST {
		h2w_frame(&wire, 2, 0, 1, []u8{0, 0, 0, 0, 0})
	}
	at := 0
	for _ in 0 ..< 4096 {
		fed := h2.connection_feed(&session.engine, wire[at:], 0)
		if !testing.expect(t, fed.error == nil) {
			return
		}
		at += fed.consumed
		for {
			view, borrowed := h2.connection_output_front(&session.engine)
			if !borrowed {
				break
			}
			_ = h2.connection_output_advance(&session.engine, view.token, len(view.bytes))
		}
		for {
			event, polled := h2.connection_poll(&session.engine)
			if !polled {
				break
			}
			_ = h2.connection_event_release(&session.engine, event.token)
		}
		if at == len(wire) && fed.status != .Yield {
			break
		}
	}
	testing.expect_value(t, at, len(wire))
	testing.expect_value(t, left(&session), 0)

	// Less than a second restores nothing; two idle seconds restore two refills.
	session.reset_refill = time.tick_now()
	h2_refill(&session)
	testing.expect_value(t, left(&session), 0)
	session.reset_refill = time.tick_add(time.tick_now(), -2 * time.Second)
	h2_refill(&session)
	testing.expect_value(t, left(&session), 2 * H2_RESET_REFILL)
	session.reset_refill = time.tick_add(time.tick_now(), -time.Hour)
	h2_refill(&session)
	testing.expect_value(t, left(&session), H2_RESET_BURST)
}

// A connection that failed waits for the peer only when it has written since:
// then its GOAWAY is under way and the peer has yet to read it. One that
// failed in silence, out of memory for instance, has nothing the peer could
// read, and closes at once.
@(test)
h2_failed_connection_waits_only_for_what_it_wrote :: proc(t: ^testing.T) {
	session: HTTP2_Session
	session.limits = h2_make_limits(8)
	if !testing.expect(
		t,
		h2.connection_init(&session.engine, {role = .Server, limits = session.limits}, {max_stream_capacity = 16}, context.allocator) == nil,
	) {
		return
	}
	session.engine_ready = true
	defer h2.connection_destroy(&session.engine)
	task: Connection_Task
	task.http2 = &session

	// Nothing is queued: the engine's first SETTINGS are taken as written.
	_ = h2.connection_feed(&session.engine, nil, 0)
	for {
		view, borrowed := h2.connection_output_front(&session.engine)
		if !borrowed {
			break
		}
		_ = h2.connection_output_advance(&session.engine, view.token, len(view.bytes))
	}
	if !testing.expect(t, !h2_output_pending(&session)) {
		return
	}
	testing.expect(t, !h2_finished(&task), "a connection with nothing wrong was given up")

	session.failed = true
	testing.expect(t, h2_finished(&task), "a connection that failed in silence waited for its peer")
	testing.expect(t, !session.lingering)

	session.parting = true
	before := time.tick_now()
	testing.expect(t, !h2_finished(&task), "a connection that failed closed on its GOAWAY")
	testing.expect(t, session.lingering)
	after := time.tick_now()
	testing.expect(
		t,
		time.tick_diff(before, session.close_deadline) >= H2_LINGER && time.tick_diff(after, session.close_deadline) <= H2_LINGER,
		"the wait for the peer is not H2_LINGER",
	)

	// The peer closed, or the wait ran out.
	session.peer_gone = true
	testing.expect(t, h2_finished(&task))
}

// Targets no handler expects are answered 400, an over-limit content-length
// 413, and neither reaches the handler nor resets the stream.
@(test)
h2_empty_target_and_oversized_length_are_answered_without_the_handler :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(&wire, 1, true, {{":method", "GET"}, {":scheme", "ftp"}, {":authority", "localhost"}, {":path", ""}})
		h2w_headers(&wire, 3, true, {{":method", "CONNECT"}, {":authority", "localhost:443"}})
		h2w_headers(
			&wire,
			5,
			false,
			{{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}, {"content-length", "999999"}},
		)
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		statuses: [3]int
		seen := 0
		for seen < 3 {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if !testing.expect(t, frame.kind != 3, "malformed request was reset instead of answered") {
				return
			}
			if frame.kind == 1 && frame.stream <= 5 {
				statuses[frame.stream / 2] = h2w_status(frame)
				seen += 1
			}
		}
		testing.expect_value(t, seen, 3)
		testing.expect_value(t, statuses[0], 400)
		testing.expect_value(t, statuses[1], 400)
		// 413 is not in the static table, so it is a literal: neither 200 nor absent.
		testing.expect_value(t, statuses[2], 0)
		testing.expect_value(t, sync.atomic_load(&state.handled), 0)
	})
}

// A head or a trailer section over the header list limit is answered 431
// (RFC 9113 section 10.5.1), as HTTP/1.1 answers one; the handler never runs
// and the stream is not reset. A request whose trailers were dropped is not
// served without them.
@(test)
h2_oversized_head_and_trailers_are_answered_431 :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		// Fields short enough for the peer's encoder, and few enough for the
		// count limit, whose list size (name, value and 32 octets each) passes
		// REQUEST_HEADER_LIMIT.
		value := strings.repeat("x", 120, context.temp_allocator)
		count := REQUEST_HEADER_LIMIT / (4 + len(value) + 32) + 4
		filler := make([][2]string, count, context.temp_allocator)
		for &field, i in filler {
			field = {fmt.tprintf("x-%02d", i), value}
		}
		head := make([dynamic][2]string, context.temp_allocator)
		append(&head, [2]string{":method", "GET"}, [2]string{":scheme", "https"}, [2]string{":authority", "localhost"}, [2]string{":path", "/"})
		append(&head, ..filler)
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(&wire, 1, true, head[:])
		h2w_headers(&wire, 3, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}})
		h2w_headers(&wire, 3, true, filler)
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		statuses := [2]int{-1, -1}
		seen := 0
		for seen < 2 {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if !testing.expectf(t, frame.kind != 3, "stream %d was reset instead of answered", frame.stream) {
				return
			}
			if frame.kind == 1 && (frame.stream == 1 || frame.stream == 3) {
				statuses[frame.stream / 2] = h2w_status(frame)
				seen += 1
			}
		}
		testing.expect_value(t, seen, 2)
		// 431 is not in the static table, so it is a literal: neither 200,
		// 400 nor 500, and not absent.
		testing.expect_value(t, statuses[0], 0)
		testing.expect_value(t, statuses[1], 0)
		testing.expect_value(t, sync.atomic_load(&state.handled), 0)
	})
}

// 100 response headers are within the request-side header count limit and
// must be delivered; a section that cannot be represented becomes a 500.
@(test)
h2_large_response_header_sets_are_delivered_or_answered_500 :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/many")
		h2w_get(&wire, 3, "/huge")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		statuses: [2]int
		seen := 0
		for seen < 2 {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if !testing.expect(t, frame.kind != 3, "large header set was reset instead of answered") {
				return
			}
			if frame.kind == 1 && frame.stream <= 3 {
				statuses[frame.stream / 2] = h2w_status(frame)
				seen += 1
			}
		}
		testing.expect_value(t, seen, 2)
		testing.expect_value(t, statuses[0], 200)
		testing.expect_value(t, statuses[1], 500)
	})
}

// The body buffer follows received bytes. With a large application limit a
// HEADERS frame alone used to commit the whole limit per stream.
@(test)
h2_request_body_buffer_grows_with_received_data :: proc(t: ^testing.T) {
	request := new(H2_Request)
	defer free(request)
	task := &request.task
	init_connection_arena(task)
	defer release_task_storage(task)
	request.limit = 64 * 1024 * 1024
	testing.expect_value(t, len(task.request.body), 0)
	// A small body takes one block of the request's arena.
	testing.expect_value(t, request_body_reserve(task, 10, 0, request.limit), Body_Growth.Grown)
	testing.expect_value(t, len(task.request.body), REQUEST_BODY_INITIAL)
	testing.expect(t, task.body_store == nil)
	copy(task.request.body, "0123456789")
	request.body_len = 10
	// Past it, storage doubles in a block of its own, and keeps what arrived.
	testing.expect_value(t, request_body_reserve(task, REQUEST_BODY_INITIAL + 1, request.body_len, request.limit), Body_Growth.Grown)
	testing.expect_value(t, len(task.request.body), 2 * REQUEST_BODY_INITIAL)
	testing.expect(t, task.body_store != nil)
	testing.expect_value(t, string(task.request.body[:10]), "0123456789")
	testing.expect_value(t, request_body_reserve(task, 100_000, request.body_len, request.limit), Body_Growth.Grown)
	testing.expect(t, len(task.request.body) >= 100_000 && len(task.request.body) < 1024 * 1024)
	testing.expect_value(t, string(task.request.body[:10]), "0123456789")
	// A known content-length never reserves beyond itself.
	release_request_body(task)
	request.limit = 5000
	request.body_len = 0
	task.request.body = nil
	testing.expect_value(t, request_body_reserve(task, 4097, 0, request.limit), Body_Growth.Grown)
	testing.expect_value(t, len(task.request.body), 5000)
	testing.expect_value(t, request_body_reserve(task, 5001, 0, request.limit), Body_Growth.Full)
	testing.expect_value(t, len(task.request.body), 5000)
}

@(test)
h2_request_body_is_assembled_across_data_frames :: proc(t: ^testing.T) {
	state := H2W_Server {
		limit = 1,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		SIZE :: 3 * REQUEST_BODY_INITIAL + 17
		body := make([]u8, SIZE)
		defer delete(body)
		for &byte, i in body {
			byte = u8('A' + i % 26)
		}
		wire: [dynamic]u8
		defer delete(wire)
		h2w_headers(&wire, 1, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}})
		for at := 0; at < SIZE; at += 1000 {
			end := min(SIZE, at + 1000)
			h2w_frame(&wire, 0, 0x1 if end == SIZE else 0, 1, body[at:end])
		}
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		received := make([]u8, SIZE)
		defer delete(received)
		count := 0
		for {
			frame, ok := h2w_next(peer)
			if !ok || frame.kind == 3 {
				break
			}
			if frame.kind == 0 && frame.stream == 1 {
				count += copy(received[count:], frame.payload)
				if frame.flags & 1 != 0 {
					break
				}
			}
		}
		if testing.expect_value(t, count, SIZE) {
			testing.expect(t, string(received) == string(body), "echoed body differs from the request body")
		}
	})
}

// A response with trailers ends its stream with a second field section.
@(test)
h2_response_trailers_follow_the_body :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/trailers")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		status, sections, data := 0, 0, 0
		ended_by: u8 = 0xff
		for {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "a response with trailers was reset") {
				return
			}
			if frame.kind == 1 {
				sections += 1
				if sections == 1 {
					status = h2w_status(frame)
				}
			}
			if frame.kind == 0 {
				data += len(frame.payload)
			}
			if frame.flags & 0x1 != 0 && frame.kind <= 1 {
				ended_by = frame.kind
				break
			}
		}
		testing.expect_value(t, status, 200)
		testing.expect_value(t, data, 4)
		testing.expect_value(t, sections, 2)
		testing.expect_value(t, ended_by, 1)
	})
}

@(test)
h2_response_with_an_illegal_trailer_drops_the_section :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/illegal-trailers")
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		status, sections, data := 0, 0, 0
		ended_by: u8 = 0xff
		for {
			frame, ok := h2w_next(peer)
			if !ok {
				break
			}
			if frame.stream != 1 {
				continue
			}
			if !testing.expect(t, frame.kind != 3, "an illegal trailer reset the response stream") {
				return
			}
			if frame.kind == 1 {
				sections += 1
				if sections == 1 {
					status = h2w_status(frame)
				}
			}
			if frame.kind == 0 {
				data += len(frame.payload)
			}
			if frame.flags & 0x1 != 0 && frame.kind <= 1 {
				ended_by = frame.kind
				break
			}
		}
		testing.expect_value(t, status, 200)
		testing.expect_value(t, data, 4)
		testing.expect_value(t, sections, 1)
		testing.expect_value(t, ended_by, 0)
	})
}

// Streams armed together expire together. Resetting the first must not hand the
// transport a write budget taken from the next stream's deadline, microseconds
// away: that write timed out and dropped the connection after one or two
// resets, without a GOAWAY, and every other stream on it was lost.
@(test)
h2_streams_expiring_together_are_all_reset_and_the_connection_survives :: proc(t: ^testing.T) {
	state := H2W_Server {
		body     = 400 * time.Millisecond,
		observed = true,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		STALLED :: 32
		wire: [dynamic]u8
		defer delete(wire)
		for i in 0 ..< STALLED {
			post := [][2]string{{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}}
			h2w_headers(&wire, u32(2 * i + 1), false, post)
		}
		if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
			return
		}
		reset := make(map[u32]bool)
		defer delete(reset)
		for len(reset) < STALLED {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok, "connection ended before every stalled stream was reset") {
				break
			}
			if !testing.expect(t, frame.kind != 7, "GOAWAY before every stalled stream was reset") {
				break
			}
			if frame.kind == 3 {
				reset[frame.stream] = true
			}
		}
		testing.expect_value(t, len(reset), STALLED)
		clear(&wire)
		h2w_get(&wire, 2 * STALLED + 1, "/")
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		answered := false
		for !answered {
			frame, ok := h2w_next(peer, true)
			if !ok {
				break
			}
			if frame.stream == 2 * STALLED + 1 && frame.kind == 1 {
				testing.expect_value(t, h2w_status(frame), 200)
				answered = true
			}
		}
		testing.expect(t, answered, "the connection did not serve a request after the resets")
	})
}

// A response stream used to be released as soon as its last frame was queued.
// To a peer that grants no flow-control credit the queued body never left, the
// stream was never reset and the owner polled it until the connection closed.
// The stream is now held until its output drains or its response deadline
// passes, then reset, and the connection keeps serving.
@(test)
h2_zero_window_response_is_reset_at_its_deadline :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		wire: [dynamic]u8
		defer delete(wire)
		h2w_get(&wire, 1, "/refuse")
		// SETTINGS_INITIAL_WINDOW_SIZE = 0
		if !testing.expect(t, h2w_preface(peer, []u8{0, 4, 0, 0, 0, 0}) && h2w_send(peer, wire[:])) {
			return
		}
		started := time.tick_now()
		resumes_started: u64
		reset := false
		for !reset {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok, "connection ended before the starved stream was reset") {
				return
			}
			if !testing.expect(t, frame.kind != 7, "GOAWAY before the starved stream was reset") {
				return
			}
			testing.expect(t, frame.kind != 0 || len(frame.payload) == 0, "body sent without flow-control credit")
			if frame.kind == 1 && frame.stream == 1 {
				resumes_started = h2w_resumes(state)
			}
			if frame.kind == 3 && frame.stream == 1 {
				testing.expect_value(t, h2w_code(frame), u32(8))
				reset = true
			}
		}
		elapsed := time.tick_since(started)
		resumes := h2w_resumes(state) - resumes_started
		testing.expectf(t, elapsed >= H2W_RESPONSE / 2, "reset after %v, before the response deadline", elapsed)
		testing.expectf(t, elapsed < H2W_RESPONSE + time.Second, "reset after %v", elapsed)
		// Waiting for credit is not spinning on it: at most the owner's
		// millisecond timer wakes the connection.
		testing.expectf(t, resumes > 0 && f64(resumes) < 3 * f64(elapsed / time.Millisecond), "%d owner turns while waiting %v for credit", resumes, elapsed)

		// A response without a body needs no credit: it ends.
		clear(&wire)
		h2w_headers(&wire, 3, true, {{":method", "HEAD"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}})
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		ended := false
		for !ended {
			frame, ok := h2w_next(peer, true)
			if !testing.expect(t, ok && frame.kind != 7, "bodiless response on a starved stream never ended") {
				return
			}
			testing.expect(t, frame.kind != 3, "bodiless response on a starved stream was reset")
			ended = frame.stream == 3 && frame.kind <= 1 && frame.flags & 1 != 0
		}

		// The connection still serves a stream the peer does grant credit to.
		clear(&wire)
		h2w_get(&wire, 5, "/")
		h2w_frame(&wire, 8, 0, 5, []u8{0, 0, 0, 100})
		if !testing.expect(t, h2w_send(peer, wire[:])) {
			return
		}
		answered, body := false, false
		for !body {
			frame, ok := h2w_next(peer, true)
			if !ok {
				break
			}
			if frame.stream == 5 && frame.kind == 1 {
				testing.expect_value(t, h2w_status(frame), 200)
				answered = true
			}
			if frame.stream == 5 && frame.kind == 0 && frame.flags & 1 != 0 {
				body = true
			}
		}
		testing.expect(t, answered && body, "the connection did not serve a request after the reset")
	})
}

// Owner turns of the connection that served /refuse.
h2w_resumes :: proc(state: ^H2W_Server) -> u64 {
	task := sync.atomic_load(&state.refused)
	if task == nil || task.tls_state == nil {
		return 0
	}
	return sync.atomic_load(&task.tls_state.executor.resumes)
}

// What a tunnel's peer sent waits in the stream's own buffer in the engine
// until the tunnel reads it. Its event is released at once, so nothing of
// another stream waits behind it; reading takes the octets in order.
@(test)
h2_tunnel_data_waits_in_its_stream_until_it_is_read :: proc(t: ^testing.T) {
	session: HTTP2_Session
	session.limits = h2_make_limits(8)
	if !testing.expect(
		t,
		h2.connection_init(&session.engine, {role = .Server, limits = session.limits}, {max_stream_capacity = 16}, context.allocator) == nil,
	) {
		return
	}
	session.engine_ready = true
	defer h2.connection_destroy(&session.engine)
	upgrades: [1]^H2_Upgrade
	session.upgrades = upgrades[:]
	task: Connection_Task
	task.http2 = &session

	wire: [dynamic]u8
	defer delete(wire)
	append(&wire, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
	h2w_frame(&wire, 4, 0, 0, nil)
	h2w_headers(&wire, 1, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/"}})
	h2w_frame(&wire, 0, 0, 1, []u8{'a', 'b', 'c'})
	h2w_frame(&wire, 0, 0, 1, []u8{'d', 'e'})
	at := 0
	for _ in 0 ..< 64 {
		fed := h2.connection_feed(&session.engine, wire[at:], 0)
		if !testing.expect(t, fed.error == nil) {
			return
		}
		at += fed.consumed
		for {
			view, borrowed := h2.connection_output_front(&session.engine)
			if !borrowed {
				break
			}
			_ = h2.connection_output_advance(&session.engine, view.token, len(view.bytes))
		}
		if at == len(wire) && fed.status != .Yield {
			break
		}
	}
	if !testing.expect_value(t, at, len(wire)) {
		return
	}

	// Everything ahead of the DATA event, the stream's HEADERS among it.
	handle: h2.Stream_Handle
	for handle.stream_id == 0 {
		event, polled := h2.connection_poll(&session.engine)
		if !testing.expect(t, polled, "no HEADERS event") {
			return
		}
		if headers, is_headers := event.payload.(h2.Headers_Event); is_headers {
			handle = headers.stream
		}
		_ = h2.connection_event_release(&session.engine, event.token)
	}

	// A tunnel on that stream that has not read anything yet.
	tunnel := H2_Upgrade {
		parent   = &task,
		handle   = handle,
		accepted = true,
	}
	upgrades[0] = &tunnel
	defer upgrades[0] = nil

	h2_pump_events(&task)
	stats, _ := h2.connection_stats(&session.engine)
	testing.expect(t, !stats.event_borrowed, "an event stays borrowed after the owner pass")
	_, queued := h2.connection_poll(&session.engine)
	testing.expect(t, !queued, "the tunnel's DATA event was held back")
	testing.expect_value(t, h2_upgrade_unread(&tunnel), 5)
	testing.expect(t, h2_upgrade_wait(&tunnel, true, false, {}) == nil)

	buffer: [4]u8
	n, error := h2_upgrade_read(&tunnel, buffer[:], {})
	testing.expect(t, error == nil && string(buffer[:n]) == "abcd")
	n, error = h2_upgrade_read(&tunnel, buffer[:], {})
	testing.expect(t, error == nil && string(buffer[:n]) == "e")
	n, error = h2_upgrade_read(&tunnel, buffer[:], {})
	testing.expect(t, n == 0 && error == .Pending)
	testing.expect_value(t, h2_upgrade_unread(&tunnel), 0)
}

// A client may keep uploading after an early 413 until it reads the answer.
// Its late DATA advances no request, but it is not abuse: the connection must
// not spend its unproductive-frame allowance on it and end the client with
// ENHANCE_YOUR_CALM. Both an over-limit content-length and a body that
// outgrows the limit are covered.
@(test)
h2_upload_after_an_early_413_is_reset_with_no_error_and_in_flight_data_is_tolerated :: proc(t: ^testing.T) {
	state: H2W_Server
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		// Data already in flight when the reset reaches the client: a full
		// initial window of 1 KB frames, as a real client sends it.
		LATE :: 48
		if !testing.expect(t, h2w_preface(peer)) {
			return
		}
		wire: [dynamic]u8
		defer delete(wire)
		filler: [1024]u8

		for stream in ([]u32{1, 3}) {
			clear(&wire)
			post := [][2]string{{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/echo"}}
			if stream == 1 {
				h2w_headers(&wire, stream, false, {post[0], post[1], post[2], post[3], {"content-length", "999999"}})
			} else {
				h2w_headers(&wire, stream, false, post)
				for _ in 0 ..< 5 {
					h2w_frame(&wire, 0, 0, stream, filler[:])
				}
			}
			if !testing.expect(t, h2w_send(peer, wire[:])) {
				return
			}
			rejected := false
			for !rejected {
				frame, ok := h2w_next(peer, true)
				if !testing.expectf(t, ok && frame.kind != 7, "stream %d: connection ended before the 413", stream) {
					return
				}
				rejected = frame.kind == 1 && frame.stream == stream
			}

			// Frames already in flight when the 413 arrived, then a PING to
			// learn that the server has read them all.
			clear(&wire)
			for _ in 0 ..< LATE {
				h2w_frame(&wire, 0, 0, stream, filler[:])
			}
			h2w_frame(&wire, 6, 0, 0, []u8{1, 2, 3, 4, 5, 6, 7, u8(stream)})
			if !testing.expect(t, h2w_send(peer, wire[:])) {
				return
			}
			acknowledged, reset := false, false
			for !acknowledged {
				frame, ok := h2w_next(peer, true)
				if !testing.expectf(t, ok, "stream %d: connection ended after late DATA", stream) {
					return
				}
				if !testing.expectf(t, frame.kind != 7, "stream %d: GOAWAY(%d) after late DATA", stream, h2w_code(frame)) {
					return
				}
				if frame.kind == 3 && frame.stream == stream {
					testing.expectf(t, h2w_code(frame) == 0, "stream %d: reset with %d, not NO_ERROR", stream, h2w_code(frame))
					reset = true
				}
				acknowledged = frame.kind == 6 && frame.flags & 1 != 0 && frame.payload[7] == u8(stream)
			}
			// RFC 9113 section 8.1: the server stops a body it will not read.
			testing.expectf(t, reset, "stream %d: no RST_STREAM(NO_ERROR) after the early 413", stream)
		}

		// And the connection still serves.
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
		testing.expect(t, answered, "the connection did not serve a request after the rejected uploads")
		testing.expect_value(t, sync.atomic_load(&state.handled), 1)
	})
}
