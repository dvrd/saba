package saba_core

import h2 "shared:async/http/v2"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import async "shared:async"
import "core:net"
import http "shared:async/http"
import "core:strconv"

// One serialized socket/engine owner, independent lazily allocated request and
// upgrade contexts. Policy grants are bounded by explicit resources/config.
H2_DEFAULT_STREAMS :: 32
H2_MAX_STREAMS :: 256
H2_STREAM_SLOTS :: 8
// What a connection asks of the engine before it has served anything: records
// for two streams, the one being served and the one before it, which waits to
// be given back; and room for two header sections, one more than the one a
// HEADERS event borrows until it is released. A record's send ring starts
// short and grows up to the send pool. A header section takes its storage
// the first time it is used and keeps it. h2_feed adds a record each time
// the connection needs another stream at once.
H2_INITIAL_STREAMS :: 2
H2_HEADER_SECTIONS :: 2
H2_FRAME_BYTES :: 16384
H2_BODY_BUFFER :: 64 * 1024
H2_BODY_CHUNKS :: 8
H2_CONTROL_FRAMES :: 8
// What a feed or a lifecycle step may do when it has nothing to parse: one
// walk over the streams of a connection.
H2_IDLE_WORK :: 64
// Writes a turn may complete in a row. A TLS write completes a turn after it
// starts, so the bound is only met by a transport that takes writes at once.
H2_WRITES :: 2 * H2_CONTROL_FRAMES
// Bodies reach the engine in chunks of one full DATA frame. The engine cuts
// a frame to the chunk, the peer's SETTINGS_MAX_FRAME_SIZE (never below
// H2_FRAME_BYTES) and the flow-control windows, so a chunk leaves no short
// frame behind it.
H2_SEND_CHUNK_BYTES :: H2_FRAME_BYTES
// A write completes a turn after it starts, so the number of writes, not
// their size, bounds how fast output leaves. One write therefore carries as
// much of the queued output as fits: the frames are packed into a staging
// buffer, as large as the chunks HTTP/1.1 writes.
H2_STAGING_BYTES :: RESPONSE_WRITE_CHUNK_BYTES
// Output that fits here is packed inside the session. A connection holds the
// larger buffer only while it has streams.
H2_STAGING_SMALL :: 1024
// How many frames of one stream may wait for the wire before the stream
// stops queueing more: enough to fill a write, and one more. A frame carries
// nine bytes of header beside its payload, so a write ends inside its fourth
// frame; counted as a whole frame, that remainder left the next write a
// frame short, and every second write went out three quarters full. A stream
// queues ahead of its first frame only while the engine's send pool has room
// for every stream.
H2_LOOKAHEAD_FRAMES :: H2_STAGING_BYTES / H2_FRAME_BYTES + 1
H2_INGRESS :: 16 * 1024
// Response field tables cover the request-side header count limit plus the
// generated :status and content-length. Larger responses become a 500.
H2_NAME_SCRATCH :: 8192
H2_FIELD_CAP :: REQUEST_HEADER_COUNT_LIMIT + 8
// Allowance for peer frames that advance no request (the engine's
// Limits.unproductive_frames): RST_STREAM, provoked stream errors, PING,
// SETTINGS, PRIORITY and empty DATA. A burst, refilled per second by
// h2_refill; a peer that outruns it is closed with ENHANCE_YOUR_CALM.
H2_RESET_BURST :: 200
H2_RESET_REFILL :: 50

// The receive window a server advertises unless configured, the protocol's
// own initial window, which is the smallest, and the largest the setting takes.
H2_RECEIVE_WINDOW :: 1024 * 1024
H2_MIN_RECEIVE_WINDOW :: 65535
H2_MAX_RECEIVE_WINDOW :: 16 * 1024 * 1024

Http2_Config :: struct {
	// Zero selects 32; values through 256 bound ordinary and WebSocket streams.
	max_concurrent_streams: int,
	// The flow-control window the server advertises, for each stream and for
	// the connection: the bytes of request body or tunnel data a client may
	// have under way before the server returns credit. A client's upload
	// speed is at most this window per round trip, so the protocol's 65535
	// holds an upload on a 50 ms path near 1.3 MiB/s. It is also what a
	// connection may hold of data the application has not read yet. Zero
	// selects H2_RECEIVE_WINDOW (1 MiB); H2_MIN_RECEIVE_WINDOW through
	// H2_MAX_RECEIVE_WINDOW otherwise.
	receive_window_bytes:   int,
}
HTTP2_Session :: struct {
	engine:                                    h2.Connection,
	allocator:                                 mem.Allocator,
	limits:                                    h2.Limits,
	engine_ready, failed, peer_gone, shutdown: bool,
	reap:                                      []h2.Stream_Handle,
	reap_count:                                int,
	requests:                                  []^H2_Request,
	cursor:                                    int,
	idle_deadline, read_expires:               time.Tick,
	// Set once the connection is closing with no streams left: bounds the GOAWAY
	// flush and the peer's acknowledgement. wake_deadline is a periodic owner
	// wake used when no stream or connection deadline is pending.
	close_deadline, wake_deadline:             time.Tick,
	reset_refill:                              time.Tick,
	read_deadline:                             async.Deadline,
	// Turns in a row that ended with nothing to do: paces the heartbeat of
	// h2_arm_timers.
	stalls:                                    uint,
	// Turns the connection's task has run, and the passes over its work they
	// made. A waiting connection takes few turns, a busy one few passes for
	// each thing it does.
	turns, passes:                             u64,
	// Events the engine has delivered: a pass that received one made progress.
	events:                                    u64,
	// Set during a pass by a stream producer that yielded: it armed no timer
	// and asks for another turn.
	yielded:                                   bool,
	// A connection that failed has written to the peer since: its GOAWAY,
	// which the peer has yet to read.
	parting:                                   bool,
	// The final GOAWAY is written, after a shutdown or after a connection
	// error, and the connection waits for the peer to close (H2_LINGER).
	lingering:                                 bool,
	// The engine's output lent to the write in flight, and how many writes
	// the connection has started.
	output_token:                              h2.Output_Token,
	output_lent:                               bool,
	writes:                                    u64,
	// Where the parts of one write are packed (H2_STAGING_BYTES).
	staging:                                   []u8,
	staging_small:                             [H2_STAGING_SMALL]u8,
	ingress:                                   [H2_INGRESS]u8,
	ingress_len:                               int,
	upgrades:                                  []^H2_Upgrade,
}

h2_make_limits :: proc(streams: int) -> h2.Limits {
	return {
		frame_payload_bytes = H2_FRAME_BYTES,
		streams = streams,
		reserved_streams = 0,
		header_block_bytes = REQUEST_HEADER_LIMIT,
		header_list_bytes = REQUEST_HEADER_LIMIT,
		header_fields = REQUEST_HEADER_COUNT_LIMIT,
		hpack_table_bytes = 4096,
		retained_body_bytes = H2_BODY_BUFFER,
		body_chunks = H2_BODY_CHUNKS,
		control_frames = H2_CONTROL_FRAMES,
		pending_settings = 4,
		pending_pings = 4,
		continuation_frames = 8,
		work_per_feed = 32 * 1024,
		unproductive_frames = H2_RESET_BURST,
	}
}

http2_config_valid :: proc(config: Http2_Config) -> bool {
	window := config.receive_window_bytes

	return(
		config.max_concurrent_streams >= 0 &&
		config.max_concurrent_streams <= H2_MAX_STREAMS &&
		(window == 0 || window >= H2_MIN_RECEIVE_WINDOW && window <= H2_MAX_RECEIVE_WINDOW) \
	)
}

// The receive window a configuration selects.
h2_receive_window :: proc(config: Http2_Config) -> int {
	if config.receive_window_bytes == 0 {
		return H2_RECEIVE_WINDOW
	}

	return config.receive_window_bytes
}

h2_stream_allowance :: proc(task: ^Connection_Task) -> int {
	configured := task.runtime.config.http2.max_concurrent_streams

	if configured == 0 {
		configured = H2_DEFAULT_STREAMS
	}

	if configured < 1 || configured > H2_MAX_STREAMS {
		return -1
	}

	if !scope_managed(task.resource_connection) {
		return configured
	}

	view, error := async.budget_snapshot(task.resource_connection)
	if error != .None || view.limits.streams == 0 {
		return 0
	}

	if view.limits.streams > u64(configured) {
		return configured
	}

	return int(view.limits.streams)
}

h2_begin :: proc(task: ^Connection_Task) -> bool {
	if task.http2 != nil {
		return true
	}
	allowance := h2_stream_allowance(task)

	if allowance < 0 {
		return false
	}

	limits := h2_make_limits(allowance)
	// The window is what one stream may send before its credit comes back,
	// and what all streams of the connection may hold unread together: the
	// engine keeps received octets in their stream's buffer until they are
	// read, inside that budget.
	window := h2_receive_window(task.runtime.config.http2)
	limits.receive_window_bytes = window
	limits.stream_receive_window_bytes = window
	// The send pool holds a chunk for every stream the connection allows, so
	// none waits for another's to be written before it has queued its first.
	// A stream queues further ahead only while that leaves the others their
	// room. A record's send ring starts short and grows up to this pool, so
	// the pool stays one chunk for every stream.
	limits.body_chunks = max(H2_BODY_CHUNKS, allowance)
	limits.retained_body_bytes = max(H2_BODY_BUFFER, 2 * allowance * H2_FRAME_BYTES, window)
	if h2.limits_validate(limits) != nil {
		return false
	}
	allocator := connection_storage_allocator(task)
	if allocator.procedure == nil {
		return false
	}
	session, alloc_error := new(HTTP2_Session, allocator)
	if alloc_error != nil || session == nil {
		return false
	}
	session.allocator = allocator
	session.limits = limits
	capacity := max(2, 2 * allowance)
	request_error, reap_error, upgrade_error: mem.Allocator_Error
	session.requests, request_error = make([]^H2_Request, allowance, allocator)
	session.reap, reap_error = make([]h2.Stream_Handle, capacity, allocator)
	session.upgrades, upgrade_error = make([]^H2_Upgrade, allowance, allocator)
	ready := request_error == nil && reap_error == nil && upgrade_error == nil

	if ready {
		options := h2.Engine_Options {
			max_stream_capacity     = capacity,
			header_sections         = H2_HEADER_SECTIONS,
			enable_push             = false,
			promise_policy          = .Decline,
			enable_connect_protocol = true,
		}

		// An absent connection scope is the zero Scope, which leaves the engine unbudgeted.
		ready =
			h2.connection_init(&session.engine, {role = .Server, limits = limits, initial_stream_capacity = min(H2_INITIAL_STREAMS, capacity), scope = task.resource_connection}, options, allocator) ==
			nil

		if ready && h2.connection_sink(&session.engine, h2_event, task) != nil {
			_ = h2.connection_destroy(&session.engine)
			ready = false
		}
	}

	if !ready {
		h2_session_free(session)
		return false
	}

	session.engine_ready = true
	session.reset_refill = time.tick_now()
	session.idle_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.header)
	task.http2 = session

	return true
}

h2_session_free :: proc(session: ^HTTP2_Session) {
	allocator := session.allocator
	delete(session.staging, allocator)
	delete(session.requests, allocator)
	delete(session.reap, allocator)
	delete(session.upgrades, allocator)
	free(session, allocator)
}

h2_destroy :: proc(task: ^Connection_Task) {
	session := task.http2
	if session == nil {
		return
	}

	h2_release_streams(task)
	task.http2 = nil

	if session.engine_ready {
		if session.output_lent {
			session.output_lent = false
			_ = h2.connection_output_advance(&session.engine, session.output_token, 0)
		}

		_ = h2.connection_destroy(&session.engine)
	}

	h2_session_free(session)
}

// Ends every request and tunnel of a connection that serves no more.
h2_release_streams :: proc(task: ^Connection_Task) {
	session := task.http2

	for stream in session.upgrades {
		if stream != nil {
			h2_upgrade_release(stream)
		}
	}

	for request in session.requests {
		if request != nil {
			h2_request_release(request, false, .Shutdown)
		}
	}
}

h2_shutdown :: proc(task: ^Connection_Task) {
	session := task.http2
	if session == nil || !session.engine_ready || session.shutdown || session.failed {
		return
	}
	error := h2.connection_shutdown_begin(&session.engine)
	if error == nil || error == h2.HTTP2_Error.Closed || error == async.Budget_Scope_Error.Closed {
		session.shutdown = true
	}
}

h2_remember :: proc(session: ^HTTP2_Session, handle: h2.Stream_Handle) {
	if session == nil || handle.stream_id == 0 {
		return
	}

	for index in 0 ..< session.reap_count {
		if session.reap[index] == handle {
			return
		}
	}

	if session.reap_count >= len(session.reap) {
		return
	}
	session.reap[session.reap_count] = handle
	session.reap_count += 1
}

// Release a finished stream's exchange lease and metadata before the next
// HEADERS frame. The grace barrier can outlive the lease; spare slots cover that.
h2_settle :: proc(task: ^Connection_Task) {
	session := task.http2
	if session == nil || !session.engine_ready || session.failed || session.reap_count == 0 {
		return
	}

	for _ in 0 ..< H2_STREAM_SLOTS {
		h2_pump_engine(task)
		if session.failed {
			return
		}
		kept := 0
		released := false

		for index in 0 ..< session.reap_count {
			handle := session.reap[index]
			error := h2.connection_reap(&session.engine, handle)

			if error == .Invalid_State {
				session.reap[kept] = handle
				kept += 1
				continue
			}

			released = true
		}

		session.reap_count = kept
		if !released {
			return
		}
	}
}

// content-length is the server's. The rest are the fields HTTP/2 forbids.
h2_skip_response_header :: proc(name: string) -> bool {
	return name == "content-length" || http.response_header_forbidden_h2_h3(name)
}

h2_clone :: proc(value: string, allocator: mem.Allocator) -> (string, bool) {
	if len(value) == 0 {
		return "", true
	}
	copy, error := strings.clone(value, allocator)

	return copy, error == nil
}

// The engine calls this from inside connection_feed and connection_lifecycle,
// as each event happens. An event's fields and strings are valid only during
// the call: what a request keeps is copied into its arena.
h2_event :: proc(user: rawptr, event: ^h2.Event_Payload) {
	task := cast(^Connection_Task)user
	session := task.http2
	session.events += 1

	switch value in event {
	case h2.Ready_Event, h2.Peer_Settings_Event, h2.Ping_Ack_Event:
	case h2.Headers_Event:
		if value.kind == .Trailers {
			request := h2_request_find(task, value.stream)

			if request != nil && request.receiving {
				if value.oversized {
					// The engine decoded and dropped a trailer section over
					// the header list limits: the request is answered 431,
					// not served without them (RFC 9113 section 10.5.1).
					observe_failure(&request.task, .Protocol_Error)
					_ = h2_request_emergency(&request.task, .Request_Header_Fields_Too_Large)
				} else {
					h2_request_trailers(request, value.summary.fields)
					h2_request_complete(&request.task)
				}
			}
		} else if value.kind == .Request {
			opened: bool

			if value.summary.protocol != "" {
				opened = h2_upgrade_open(task, value)
			} else {
				opened = h2_request_open(task, value)
			}

			if !opened {
				_ = h2.connection_reset(&session.engine, value.stream, .Refused_Stream)
				h2_remember(session, value.stream)
			}
		}
	case h2.Data_Event:
		// The octets wait in the stream's buffer in the engine. A tunnel
		// reads them when its application does, and one nobody reads
		// holds a window of them, no more. A request takes them into
		// its body here. Anything else has no reader: its octets are
		// dropped, and their connection credit comes back at once.
		if stream := h2_upgrade_find(task, value.stream); stream != nil {
			if !stream.accepted {
				_ = h2.connection_read_drop(&session.engine, value.stream)
			}
		} else if request := h2_request_find(task, value.stream); request != nil {
			h2_request_data(request, value)
		} else {
			_ = h2.connection_read_drop(&session.engine, value.stream)
		}
	case h2.Stream_End_Event:
		if stream := h2_upgrade_find(task, value.stream); stream != nil {
			stream.remote_end = true
		}

		if request := h2_request_find(task, value.stream); request != nil && request.receiving {
			h2_request_complete(&request.task)
		}
	case h2.Reset_Event:
		if stream := h2_upgrade_find(task, value.stream); stream != nil {
			h2_upgrade_reset(stream)
		}

		if request := h2_request_find(task, value.stream); request != nil {
			h2_request_release(request, false, .Peer_Closed)
		}

		h2_remember(session, value.stream)
	case h2.Promise_Event:
	// promise_policy is Decline: the engine refuses the promise itself.
	case h2.Goaway_Event:
		session.peer_gone = value.code != .No_Error
		h2_shutdown(task)
	case h2.Terminal_Event:
		session.failed = true
	case h2.Not_Processed_Event:
		h2_remember(session, value.stream)
	}
}

// Rapid reset (CVE-2023-44487) and its relatives: the engine spends one token
// of Limits.unproductive_frames per frame that advances no request and ends
// the connection itself when none are left. It has no clock, so the owner
// returns H2_RESET_REFILL tokens for every whole second that has passed.
h2_refill :: proc(session: ^HTTP2_Session) {
	elapsed := time.tick_diff(session.reset_refill, time.tick_now())

	if elapsed < time.Second {
		return
	}

	seconds := i64(elapsed / time.Second)
	session.reset_refill = time.tick_add(session.reset_refill, time.Duration(seconds) * time.Second)
	_ = h2.connection_unproductive_refill(&session.engine, int(min(seconds * H2_RESET_REFILL, H2_RESET_BURST)))
}

h2_earlier :: proc(deadline: ^time.Tick, candidate: time.Tick) {
	if candidate != (time.Tick{}) && (deadline^ == (time.Tick{}) || time.tick_diff(candidate, deadline^) > 0) {
		deadline^ = candidate
	}
}

// The earliest pending stream or connection deadline, expired or not; zero
// when none is set. The idle deadline counts only while no stream is open,
// and the close deadline replaces it once the connection is closing.
h2_earliest_deadline :: proc(task: ^Connection_Task) -> time.Tick {
	session := task.http2
	deadline: time.Tick
	streams := false

	for request in session.requests {
		if request != nil {
			streams = true
			h2_earlier(&deadline, request.body_deadline if request.receiving else request.response_deadline)
		}
	}

	for stream in session.upgrades {
		if stream != nil {
			streams = true
			h2_earlier(&deadline, stream.deadline)
		}
	}

	if session.close_deadline != (time.Tick{}) {
		h2_earlier(&deadline, session.close_deadline)
	} else if !streams {
		h2_earlier(&deadline, session.idle_deadline)
	}

	return deadline
}

// The deadline the transport reads up to: h2_earliest_deadline, or a wake of
// its own when that is unset or already expired. An expired deadline is never
// returned: the owner retires it in this same turn, and a zero transport
// budget would make every read and write time out before it could run.
h2_next_deadline :: proc(task: ^Connection_Task) -> time.Tick {
	session := task.http2
	deadline := h2_earliest_deadline(task)

	if deadline == (time.Tick{}) || deadline_expired(deadline) {
		if session.wake_deadline == (time.Tick{}) || deadline_expired(session.wake_deadline) {
			session.wake_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.idle)
		}

		return session.wake_deadline
	}

	return deadline
}

// A write gets its own budget, the response timeout, ended early only by the
// close deadline once the connection is closing. Stream deadlines are when the
// owner acts on a stream, not how long a frame may take to leave: streams armed
// together expire microseconds apart, and a write bounded by the next one timed
// out, which drops the whole connection.
h2_write_deadline :: proc(task: ^Connection_Task) -> time.Tick {
	session := task.http2
	deadline := time.tick_add(time.tick_now(), task.runtime.timeouts.response)
	if session.close_deadline != (time.Tick{}) {
		h2_earlier(&deadline, session.close_deadline)
	}

	return deadline
}

// Starts the bounded close of an idle or failed connection. True only on a
// state change, so an expired deadline cannot keep the owner turn busy.
h2_check_deadlines :: proc(task: ^Connection_Task) -> bool {
	session := task.http2
	streams := h2_has_streams(task)
	progress := false

	// A connection still working through what the peer sent, or still sending
	// what it owes, is not idle: a burst of small frames read in one go can take
	// longer to answer than the idle timeout. Idleness starts when both are done.
	// The write deadline bounds a peer that never reads.
	if !streams && (session.ingress_len > 0 || h2_output_pending(session)) {
		session.idle_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.idle)
	}

	if server_is_draining(task.runtime) {
		h2_shutdown(task)
	}

	if session.close_deadline == (time.Tick{}) &&
	   !streams &&
	   (session.shutdown || session.failed || deadline_expired(session.idle_deadline)) {
		session.close_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.response)
		progress = true
	}

	if session.close_deadline != (time.Tick{}) {
		// SETTINGS still awaiting acknowledgement can defer GOAWAY; keep trying.
		h2_shutdown(task)

		if !session.peer_gone && deadline_expired(session.close_deadline) {
			// The peer neither read the GOAWAY nor closed. Stop waiting for it.
			session.peer_gone = true
			progress = true
		}
	}

	return progress
}

h2_read :: proc(task: ^Connection_Task) -> (bool, bool) {
	session := task.http2
	// A connection that failed reads again once its GOAWAY is written, and
	// only to see the peer close (h2_finished).
	if session.peer_gone || session.failed && !session.lingering {
		return false, false
	}
	if session.ingress_len == len(session.ingress) {
		return false, false
	}
	expires := h2_next_deadline(task)

	if session.read_expires != expires {
		session.read_expires = expires
		session.read_deadline = async.deadline_after(
			&task.runtime.executor,
			max(time.Duration(0), time.tick_diff(time.tick_now(), expires)),
		)
	}

	// Preserve the exact async deadline while a TLS read is outstanding. Rebuilding
	// it from two clock samples would repeatedly cancel the same read under load.
	n, error := transport_read(task, session.ingress[session.ingress_len:], session.read_deadline)

	if n > 0 && !session.failed {
		session.ingress_len += n
		session.idle_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.idle)
	}

	if error == .Pending {
		return n > 0, true
	}

	if async.is_timeout(error) {
		if task.tls_state != nil && tls_timed_out(task.tls_state.error) {
			task.tls_state.error = nil
		}
		return n > 0, false
	}

	if error != nil || n == 0 {
		session.peer_gone = true
	}

	return n > 0, false
}

h2_feed :: proc(task: ^Connection_Task) -> bool {
	session := task.http2
	if !session.engine_ready {
		return false
	}
	progress := false
	source := session.ingress[:session.ingress_len] if !session.failed else nil
	h2_refill(session)
	// The budget counts octets parsed, and also streams visited: with nothing
	// to parse, a feed spends all of it walking the streams over and over.
	work := u32(session.limits.work_per_feed) if len(source) > 0 else H2_IDLE_WORK
	fed := h2.connection_feed(&session.engine, source, work)
	// Only input the engine took is progress. Its own work counts every
	// stream it visits, with or without anything to do for it: taken for
	// progress, that kept a busy connection running pass after pass while it
	// waited for a write, at eight times the cost of the requests it served.

	if fed.consumed > 0 {
		remain := session.ingress_len - fed.consumed
		copy(session.ingress[:], session.ingress[fed.consumed:session.ingress_len])
		session.ingress_len = remain
		progress = true
	}

	if h2_connection_fatal(fed.error) {
		session.failed = true
		session.ingress_len = 0
	}

	if fed.status == .Backpressure && fed.reason == .Metadata {
		stats, ok := h2.connection_stats(&session.engine)

		if ok && stats.metadata_capacity < stats.max_stream_capacity {
			// One record more, not twice as many: the engine never gives a
			// record back, so a connection keeps what its busiest moment
			// needed and nothing beyond it.
			capacity := stats.metadata_capacity + 1

			if h2.connection_reserve_streams(&session.engine, capacity) == nil {
				progress = true
			}
		}
	}

	return progress
}

h2_output_pending :: proc(session: ^HTTP2_Session) -> bool {
	stats, ok := h2.connection_stats(&session.engine)

	return ok && (stats.output_count > 0 || stats.output_borrowed)
}

// Writes the frames the engine has queued until the queue is empty or the
// transport would block. Returns whether bytes moved and whether the write
// is waiting for the transport.
h2_write :: proc(task: ^Connection_Task) -> (progress: bool, waiting: bool) {
	for _ in 0 ..< H2_WRITES {
		moved, blocked := h2_write_once(task)
		progress ||= moved

		if blocked {
			return progress, true
		}

		if !moved {
			break
		}
	}

	return progress, false
}

// One write of queued output: every frame the engine lends, up to what the
// staging buffer holds, goes out together.
h2_write_once :: proc(task: ^Connection_Task) -> (bool, bool) {
	session := task.http2
	state := task.tls_state
	if state == nil {
		return false, false
	}
	// A transport that already failed or timed out a write cannot carry more.
	if session.peer_gone && !state.write_started {
		return false, false
	}
	task.deadline = async.deadline_after(
		&task.runtime.executor,
		max(0, time.tick_diff(time.tick_now(), h2_write_deadline(task))),
	)

	if !state.write_started {
		if !h2_output_pending(session) {
			return false, false
		}
		parts: [h2.OUTPUT_GATHER_PARTS][]u8
		token, count := h2.connection_output_gather(&session.engine, parts[:])
		if count == 0 {
			return false, false
		}
		session.output_token, session.output_lent = token, true
		sync.atomic_add(&session.writes, 1)
		n, error := transport_write(task, h2_pack_output(session, parts[:count]), task.deadline)

		return h2_written(task, n, error)
	}

	n, error := transport_write(task, nil, task.deadline)

	return h2_written(task, n, error)
}

// Takes the result of the write in flight, if it has one yet. A pass does
// this before its streams queue more: only then does the engine's queue show
// what still waits for the wire, and the next write starts with a full load.
h2_write_settle :: proc(task: ^Connection_Task) -> bool {
	state := task.tls_state
	if state == nil || !state.write_started {
		return false
	}
	task.deadline = async.deadline_after(
		&task.runtime.executor,
		max(0, time.tick_diff(time.tick_now(), h2_write_deadline(task))),
	)
	n, error := transport_write(task, nil, task.deadline)
	moved, _ := h2_written(task, n, error)

	return moved
}

// Takes the result of a write and returns the lent output to the engine: n
// bytes of it left, the rest is lent again by the next write.
h2_written :: proc(task: ^Connection_Task, n: int, error: async.Error) -> (bool, bool) {
	session := task.http2
	if error == .Pending {
		return false, true
	}

	if !session.output_lent {
		return n > 0, false
	}
	session.output_lent = false

	if error != nil || n <= 0 {
		_ = h2.connection_output_advance(&session.engine, session.output_token, 0)
		session.peer_gone = true

		return false, false
	}

	// What a connection writes after it failed is its parting word.
	if session.failed {
		session.parting = true
	}

	if h2.connection_output_advance(&session.engine, session.output_token, n) != nil {
		session.failed = true
	} else if task.observed {
		task.event.bytes_sent += u64(n)
	}

	return true, false
}

// The bytes of one write: a single part as it is, several parts packed in
// wire order into the session's staging buffer, as many as it holds. What
// does not fit stays with the engine for the next write.
h2_pack_output :: proc(session: ^HTTP2_Session, parts: [][]u8) -> []u8 {
	if len(parts) == 1 {
		return parts[0]
	}

	total := 0
	for part in parts {
		total += len(part)
	}

	staging := session.staging_small[:]
	if total > len(staging) {
		if session.staging == nil {
			// Without it the write is only smaller.
			session.staging, _ = make([]u8, H2_STAGING_BYTES, session.allocator)
		}
		if session.staging != nil {
			staging = session.staging
		}
	}

	used := 0
	for part in parts {
		used += copy(staging[used:], part)
		if used == len(staging) {
			break
		}
	}

	return staging[:used]
}

// An idle connection holds no staging buffer.
h2_release_staging :: proc(task: ^Connection_Task) {
	session := task.http2
	if session.staging == nil || session.output_lent || h2_has_streams(task) || h2_output_pending(session) {
		return
	}
	delete(session.staging, session.allocator)
	session.staging = nil
}

h2_pump_engine :: proc(task: ^Connection_Task) {
	session := task.http2
	work := u32(session.limits.work_per_feed)

	// One round frames one chunk at most. Another is worth its walk over the
	// streams only while the last one changed what is queued.
	for _ in 0 ..< H2_CONTROL_FRAMES {
		before, _ := h2.connection_stats(&session.engine)
		fed := h2.connection_feed(&session.engine, nil, H2_IDLE_WORK)
		flushed := h2.connection_flush(&session.engine, work)
		life := h2.connection_lifecycle(&session.engine, H2_IDLE_WORK)
		if h2_connection_fatal(flushed.error) {
			session.failed = true
		}
		if h2_connection_fatal(life.error) {
			session.failed = true
		}
		if session.failed {
			break
		}
		after, _ := h2.connection_stats(&session.engine)
		if fed.consumed == 0 &&
		   after.output_count == before.output_count &&
		   after.output_bytes == before.output_bytes &&
		   after.local_settings_pending == before.local_settings_pending {
			break
		}
	}
}

// The send pool or a budget scope is full. The caller retries; the stream stays.
h2_limited :: proc(error: h2.Error) -> bool {
	return error == h2.HTTP2_Error.Limit_Exceeded || error == async.Budget_Scope_Error.Limit_Exceeded
}

// A connection ends on the engine's own refusal, other than a full send pool
// or a connection already closed, and on a peer's protocol code. An allocator
// or a budget scope refusing is the caller's to retry or fail per stream.
h2_connection_fatal :: proc(error: h2.Error) -> bool {
	switch cause in error {
	case h2.HTTP2_Error:
		return cause != .None && cause != .Limit_Exceeded && cause != .Header_Section_Oversized && cause != .Closed
	case h2.Error_Code:
		return true
	case mem.Allocator_Error, async.Budget_Scope_Error:
		return false
	}

	return error != nil
}

h2_finished :: proc(task: ^Connection_Task) -> bool {
	session := task.http2
	if session == nil || !session.engine_ready {
		return true
	}
	pending := h2_output_pending(session)
	writing := task.tls_state != nil && task.tls_state.write_started
	if writing {
		return false
	}
	// Queued frames cannot outlive the transport that would have carried them.
	if session.peer_gone {
		return true
	}
	if pending {
		return false
	}

	if session.failed {
		// A connection that failed and has told the peer nothing since
		// leaves nothing for the peer to read: it closes at once.
		if !session.parting {
			return true
		}
	} else {
		if h2_has_streams(task) {
			return false
		}

		if !session.shutdown {
			return false
		}
		stats, ok := h2.connection_shutdown_status(&session.engine)
		if !ok {
			return false
		}

		if stats.phase == .Aborted {
			return true
		}

		if stats.phase != .Draining && stats.phase != .Complete {
			return false
		}
	}

	// The final GOAWAY is written: the one that ends a shutdown, or the one
	// that names a connection error. Closing now would reset the connection
	// if the peer has sent anything this side did not read, or sends anything
	// more, and after a reset the peer may never see what it had not read
	// yet, that GOAWAY included: a reset where it was owed the reason and the
	// last stream that was served. The peer closes once it has read it: the
	// connection waits for that, reading and ignoring what still arrives,
	// until the close deadline says the peer is gone. A connection that
	// failed serves nothing while it waits.
	if !session.lingering {
		session.lingering = true
		if session.failed {
			h2_release_streams(task)
		}
		linger := time.tick_add(time.tick_now(), H2_LINGER)
		h2_earlier(&session.close_deadline, linger)
	}

	return false
}

// How long a connection that has sent its final GOAWAY waits for the peer to
// close before it closes the connection itself.
H2_LINGER :: time.Second

// The longest heartbeat of a waiting connection: a millisecond shifted this far.
H2_HEARTBEAT_SHIFT :: 10

// Arms the timers of a turn that ended with nothing to do, and reports whether
// one is pending. Everything a connection waits for wakes its task by itself:
// the peer through the armed read or write, a deferred response through its
// signal, the server's drain through the wake every HTTP/2 connection is
// registered for, and time through the timers the tunnels and stream
// producers armed while they were polled this turn and the ones armed here.
//
// Here: the earliest deadline of a request, a tunnel or the connection, and a
// heartbeat. A connection whose input or output is stuck inside this turn (the
// engine has not taken the bytes read, queued frames were neither written nor
// refused, or the read gave up at its deadline and is not armed) is polled
// again a millisecond from now, since no event announces the end of such a
// state. A connection that only waits beats slower each idle turn, from a
// millisecond to about a second: the beat is a net under the wakes above, not
// one of them.
h2_arm_timers :: proc(task: ^Connection_Task, read_armed, write_armed: bool) -> bool {
	session := task.http2
	executor := &task.runtime.executor
	timed := false

	if deadline := h2_earliest_deadline(task); deadline != (time.Tick{}) {
		// A deadline that passed since this pass looked at it is acted on a
		// millisecond from now rather than in a turn that would not end.
		left := max(time.Millisecond, time.tick_diff(time.tick_now(), deadline))
		timed = async.sleep_until_earlier(executor, async.deadline_after(executor, left)) == .Pending
	}

	reading := read_armed || session.failed || session.peer_gone || session.ingress_len == len(session.ingress)
	stuck := session.ingress_len > 0 || !reading || !write_armed && h2_output_pending(session)
	beat := time.Duration(0)

	if stuck {
		beat = time.Millisecond
	} else if h2_has_streams(task) {
		beat = time.Millisecond << min(session.stalls, H2_HEARTBEAT_SHIFT)
		session.stalls = min(session.stalls + 1, H2_HEARTBEAT_SHIFT)
	}

	if beat > 0 && async.sleep_until_earlier(executor, async.deadline_after(executor, beat)) == .Pending {
		timed = true
	}

	return timed
}

h2_step :: proc(task: ^Connection_Task) -> async.Resume_Result {
	session := task.http2
	if session == nil || !session.engine_ready {
		return .Done
	}

	if async.cancelled(&task.task) {
		if !session.failed {
			_ = h2.connection_abort(&session.engine)
		}
		return .Done
	}

	sync.atomic_add(&session.turns, 1)
	waiting := false
	// Set while every pass of the turn moved something.
	moving := true

	for _ in 0 ..< 8 {
		progress := false
		sync.atomic_add(&session.passes, 1)
		session.yielded = false
		h2_settle(task)
		events := session.events
		if h2_check_deadlines(task) {
			progress = true
		}
		read_progress, read_wait := h2_read(task)
		if read_progress {
			progress = true
		}
		if read_wait {
			waiting = true
		}
		if h2_feed(task) {
			progress = true
		}
		if h2_write_settle(task) {
			progress = true
		}

		if h2_requests_pump(task) {
			progress = true
		}

		if h2_upgrade_pump(task) {
			progress = true
		}
		h2_pump_engine(task)
		if h2_requests_finish(task) {
			// Their streams are reaped before the write, so that what the
			// engine sends for a closed stream leaves with its last frames.
			h2_settle(task)
			progress = true
		}
		if session.events != events {
			progress = true
		}
		write_progress, write_wait := h2_write(task)
		if write_progress {
			progress = true
		}
		if write_wait {
			waiting = true
		}
		if h2_finished(task) {
			return .Done
		}
		if progress {
			session.stalls = 0
			continue
		}

		// A producer that yielded is asked again after the worker's other
		// tasks, as it would be on a connection of its own.
		if session.yielded {
			return .Yield
		}

		// Nothing moved this pass: the turn ends, and the task sleeps until
		// something it waits for wakes it.
		h2_release_staging(task)
		timed := h2_arm_timers(task, read_wait, write_wait)

		if waiting || timed {
			return .Waiting
		}
		moving = false
		break
	}

	if h2_finished(task) {
		return .Done
	}

	// The bounded turn ran out while its work was still moving: more is ready
	// now, whether or not the peer sends another byte. Yielding lets the other
	// tasks of the worker run first and then continues; waiting for a timer
	// here would cap a connection at one turn of output per tick.
	if moving {
		return .Yield
	}

	if h2_has_streams(task) || h2_output_pending(session) {
		_ = async.sleep_until_earlier(
			&task.runtime.executor,
			async.deadline_after(&task.runtime.executor, time.Millisecond),
		)
	}

	if waiting {
		return .Waiting
	}

	return .Yield
}

H2_Upgrade :: struct {
	parent:                                                                       ^Connection_Task,
	handle:                                                                       h2.Stream_Handle,
	connection:                                                                   Connection_Task,
	response:                                                                     Response,
	accepted, headers_sent, remote_end, remote_reset, app_done, fin_sent, failed: bool,
	body_sent:                                                                    int,
	// Bounds every phase the h2 owner drives: the handshake response, a refused
	// tunnel's ordinary response and the final FIN. Zero while an accepted
	// tunnel runs, where the upgraded protocol owns its own timers.
	deadline:                                                                     time.Tick,
}

h2_upgrade_find :: proc(task: ^Connection_Task, handle: h2.Stream_Handle) -> ^H2_Upgrade {
	for stream in task.http2.upgrades {
		if stream != nil && stream.handle == handle {
			return stream
		}
	}

	return nil
}
h2_has_streams :: proc(task: ^Connection_Task) -> bool {
	for stream in task.http2.upgrades {
		if stream != nil {
			return true
		}
	}

	for request in task.http2.requests {
		if request != nil {
			return true
		}
	}

	return false
}
h2_upgrade_release :: proc(stream: ^H2_Upgrade) {
	if stream == nil {
		return
	}

	parent := stream.parent
	session := parent.http2

	// What the tunnel never read goes: the engine reaps no stream that
	// still holds octets.
	if session.engine_ready {
		_ = h2.connection_read_drop(&session.engine, stream.handle)
	}

	task := &stream.connection
	drop_upgrade(task)
	discard_request_response(&stream.connection, &stream.response)
	finish_request_context(task)
	release_task_storage(task)

	for &slot in session.upgrades {
		if slot == stream {
			slot = nil
			break
		}
	}

	h2_remember(session, stream.handle)
	session.idle_deadline = time.tick_add(time.tick_now(), parent.runtime.timeouts.idle)
	free(stream, session.allocator)
}

h2_upgrade_open :: proc(parent: ^Connection_Task, event: h2.Headers_Event) -> bool {
	session := parent.http2
	slot := -1

	for stream, i in session.upgrades {
		if stream == nil {
			slot = i
			break
		}
	}

	if slot < 0 ||
	   event.end_stream ||
	   session.shutdown ||
	   session.close_deadline != (time.Tick{}) ||
	   server_is_draining(parent.runtime) ||
	   !h2_target_valid(event.summary.path) {
		return false
	}

	stream, allocated := new(H2_Upgrade, session.allocator)

	if allocated != nil {
		return false
	}

	stream.parent = parent
	stream.handle = event.stream
	stream.deadline = time.tick_add(time.tick_now(), parent.runtime.timeouts.response)
	task := &stream.connection
	task.runtime = parent.runtime
	task.connection = {
		_task          = task,
		_secure        = true,
		_peer_identity = tls_peer_identity(&parent.connection),
		socket         = net.TCP_Socket(-1),
		_timeouts      = parent.runtime.timeouts,
	}

	if scope_managed(parent.resource_connection) {
		retained, e := async.budget_retain_scope(parent.resource_connection)

		if e != .None {
			free(stream, session.allocator)
			return false
		}

		task.resource_connection = retained
	}

	session.upgrades[slot] = stream

	if !start_operation_resources(task) {
		h2_upgrade_release(stream)
		return false
	}

	init_connection_arena(task)
	allocator := mem.dynamic_arena_allocator(&task.arena)
	summary := event.summary
	method, method_ok := h2_clone(summary.method, allocator)
	target, target_ok := h2_clone(summary.path, allocator)
	protocol, protocol_ok := h2_clone(summary.protocol, allocator)

	if !method_ok || !target_ok || !protocol_ok {
		h2_upgrade_release(stream)
		return false
	}

	headers, he := make([]Header, len(summary.fields) + 1, allocator)

	if he != nil {
		h2_upgrade_release(stream)
		return false
	}

	count := 0
	has_host := false

	for field in summary.fields {
		if len(field.name) == 0 || field.name[0] == ':' {
			continue
		}

		name, nok := h2_clone(field.name, allocator)
		value, vok := h2_clone(field.value, allocator)

		if !nok || !vok {
			h2_upgrade_release(stream)
			return false
		}

		headers[count] = {name, value}
		has_host ||= strings.equal_fold(name, "host")
		count += 1
	}

	if !has_host && summary.authority != "" {
		authority, aok := h2_clone(summary.authority, allocator)

		if !aok {
			h2_upgrade_release(stream)
			return false
		}

		headers[count] = {"host", authority}
		count += 1
	}

	if count > REQUEST_HEADER_COUNT_LIMIT {
		h2_upgrade_release(stream)
		return false
	}

	task.request = {
		resources         = task.resource_operation,
		backing_allocator = connection_storage_allocator(task),
		allocator         = allocator,
		method            = received_method(method),
		method_text       = method,
		path              = target,
		protocol          = protocol,
		version           = "HTTP/2",
		headers           = headers[:count],
	}

	task.request.authority = header_value(&task.request, "Host")

	if at := strings.index_byte(target, '?'); at >= 0 {
		task.request.path = target[:at]
		task.request.query = target[at + 1:]
	}

	response := dispatch_request(task)

	if !resource_copy_response(task, &response) {
		discard_request_response(task, &response)
		h2_upgrade_release(stream)
		return false
	}

	if response.status == .None {
		response.status = .OK
	}

	stream.accepted =
		response.upgrade.resume != nil &&
		int(response.status) >= 200 &&
		int(response.status) < 300 &&
		!stream_present(response.stream) &&
		!deferred_present(response.deferred)
	upgrade_present := response.upgrade.resume != nil || response.upgrade.drop != nil || response.upgrade.data != nil

	if upgrade_present && !stream.accepted || stream_present(response.stream) || deferred_present(response.deferred) {
		discard_request_response(task, &response)
		response = {
			status = .Not_Implemented,
		}
	}

	if stream.accepted {
		task.upgrade = response.upgrade
		response.upgrade = {}
	}

	stream.response = response

	return true
}

// The octets the tunnel's peer sent and its application has not read.
h2_upgrade_unread :: proc(stream: ^H2_Upgrade) -> int {
	session := stream.parent.http2
	if session == nil || !session.engine_ready {
		return 0
	}
	receive, known := h2.connection_stream_receive(&session.engine, stream.handle)

	return receive.unread if known else 0
}
h2_upgrade_read :: proc(data: rawptr, destination: []u8, deadline: async.Deadline) -> (int, async.Error) {
	stream := cast(^H2_Upgrade)data
	session := stream.parent.http2

	if stream.remote_reset {
		return 0, .Host_Cancelled
	}

	if h2_upgrade_expired(stream, deadline) {
		return 0, .Deadline_Exceeded
	}

	if len(destination) == 0 {
		return 0, {}
	}

	// Reading returns the octets' credit to the peer. Empty or padding-only
	// DATA is legal HTTP/2 framing, not the end of the tunnel.
	n, error := h2.connection_read(&session.engine, stream.handle, destination)
	if error != nil {
		return 0, .Handle_Closed
	}
	if n > 0 {
		return n, {}
	}

	if stream.remote_end {
		return 0, .EOF
	}

	return 0, .Pending
}
h2_upgrade_write :: proc(data: rawptr, source: []u8, deadline: async.Deadline) -> (int, async.Error) {
	stream := cast(^H2_Upgrade)data

	if stream.remote_reset {
		return 0, .Host_Cancelled
	}

	if h2_upgrade_expired(stream, deadline) {
		return 0, .Deadline_Exceeded
	}

	if stream.fin_sent {
		return 0, .Handle_Closed
	}

	amount := min(len(source), H2_SEND_CHUNK_BYTES)

	if amount == 0 {
		return 0, {}
	}

	chunk, e := async.owned_copy_bounded(source[:amount], H2_SEND_CHUNK_BYTES, connection_storage_allocator(&stream.connection))

	if e != nil {
		return 0, mem.Allocator_Error.Out_Of_Memory
	}

	error := h2.connection_send_data(&stream.parent.http2.engine, stream.handle, &chunk, false)

	if error != nil {
		async.owned_destroy(&chunk)
		return 0, .Pending if h2_limited(error) else .Handle_Closed
	}

	return amount, {}
}
h2_upgrade_wait :: proc(data: rawptr, read, write: bool, deadline: async.Deadline) -> async.Error {
	stream := cast(^H2_Upgrade)data

	if stream.remote_reset {
		return .Host_Cancelled
	}

	if read && (stream.remote_end || h2_upgrade_unread(stream) > 0) {
		return {}
	}

	if deadline.epoch != 0 {
		return async.error_from_runtime(async.sleep_until_earlier(&stream.parent.runtime.executor, deadline))
	}

	return .Pending
}

h2_upgrade_io :: proc(stream: ^H2_Upgrade) -> Upgrade_IO {
	return {
		runtime = &stream.parent.runtime.executor,
		connection = &stream.connection.connection,
		stream_data = stream,
		stream_read = h2_upgrade_read,
		stream_write = h2_upgrade_write,
		stream_wait = h2_upgrade_wait,
	}
}

// origin-form or the OPTIONS asterisk. The engine also admits an empty path
// for non-HTTP schemes and plain CONNECT, which no handler expects. The path
// itself is the shared request-target check.
h2_target_valid :: proc(path: string) -> bool {
	return path == "*" || (len(path) > 0 && path[0] == '/' && http.request_target_valid(path))
}

h2_status_digits :: proc(status: HTTP_Status) -> [3]u8 {
	code := int(status)

	return {u8('0' + code / 100), u8('0' + code / 10 % 10), u8('0' + code % 10)}
}

// Appends the ASCII-lowercased name to scratch and returns the view of it.
// The caller has already checked len(name) <= len(scratch)-used^.
h2_append_lower :: proc(scratch: []u8, used: ^int, name: string) -> string {
	start := used^

	for byte in transmute([]u8)name {
		lower := byte

		if lower >= 'A' && lower <= 'Z' {
			lower += 32
		}

		scratch[used^] = lower
		used^ += 1
	}

	return string(scratch[start:used^])
}

// Response fields sent never indexed (RFC 7541 section 7.1): no HPACK or QPACK
// table keeps them. Names are lowercase.
response_field_sensitive :: proc(lower: string) -> bool {
	switch lower {
	case "set-cookie", "cookie", "authorization", "proxy-authorization":
		return true
	}
	return false
}

// Appends the lowercased headers as HPACK fields, without the fields this
// protocol skips. Values lose the SP and HTAB at either end. False means the
// field table or name scratch is full, or a name or value is not a field.
h2_append_response_fields :: proc(
	fields: []async.Hpack_Field,
	count: ^int,
	names: []u8,
	used: ^int,
	headers: []Header,
	trailers := false,
) -> bool {
	for header in headers {
		if count^ == len(fields) || len(header.name) > len(names) - used^ {
			return false
		}

		start := used^
		lower := h2_append_lower(names, used, header.name)

		if h2_skip_response_header(lower) || trailers && trailer_field_forbidden(lower) {
			used^ = start
			continue
		}

		value := http.header_value_trim(header.value)
		if !http.header_name_valid(lower) || !http.header_value_valid(value) {
			return false
		}

		fields[count^] = {lower, value, response_field_sensitive(lower)}
		count^ += 1
	}

	return true
}

h2_upgrade_headers :: proc(stream: ^H2_Upgrade) -> bool {
	if stream.headers_sent {
		return true
	}

	fields: [H2_FIELD_CAP]async.Hpack_Field
	names: [H2_NAME_SCRATCH]u8
	date_text: [http.DATE_LENGTH]u8
	used := 0
	count := 1
	status := h2_status_digits(stream.response.status)
	fields[0] = {":status", string(status[:]), false}

	if !h2_append_response_fields(fields[:], &count, names[:], &used, stream.response.headers) {
		// The response cannot be represented: answer 500 and never start the tunnel.
		drop_upgrade(&stream.connection)
		discard_request_response(&stream.connection, &stream.response)
		stream.response = {
			status = .Internal_Server_Error,
		}
		stream.accepted = false
		count = 1
		status = h2_status_digits(stream.response.status)
		fields[0] = {":status", string(status[:]), false}
	}

	if int(stream.response.status) >= 200 && count < len(fields) {
		dated := false
		for i in 0 ..< count {
			if fields[i].name == "date" {
				dated = true
				break
			}
		}
		if !dated {
			fields[count] = {"date", http.date_format(date_text[:], time.now()), false}
			count += 1
		}
	}

	end := !stream.accepted && len(stream.response.body) == 0
	e := h2.connection_send_headers(&stream.parent.http2.engine, stream.handle, fields[:count], end)

	if h2_limited(e) {
		return false
	}

	if e != nil {
		_ = h2.connection_reset(&stream.parent.http2.engine, stream.handle, .Cancel)
		stream.app_done = true
		stream.failed = true
		return true
	}

	stream.headers_sent = true
	stream.fin_sent = end

	if stream.accepted {
		stream.deadline = {}
	}

	return true
}
h2_upgrade_pump :: proc(parent: ^Connection_Task) -> bool {
	progress := false

	for stream in parent.http2.upgrades {
		if stream == nil {
			continue
		}

		// A peer that withholds flow-control credit or never reads cannot pin the
		// stream: the owner-driven phases share one response budget.
		if deadline_expired(stream.deadline) {
			_ = h2.connection_reset(&parent.http2.engine, stream.handle, .Cancel)
			h2_upgrade_release(stream)
			progress = true
			continue
		}

		if !h2_upgrade_headers(stream) {
			continue
		}

		if stream.failed {
			h2_upgrade_release(stream)
			progress = true
			continue
		}

		if stream.fin_sent {
			stream.connection.response_finished = true
			h2_upgrade_release(stream)
			progress = true
			continue
		}

		if !stream.accepted {
			if stream.body_sent < len(stream.response.body) {
				part := stream.response.body[stream.body_sent:][:min(
					H2_SEND_CHUNK_BYTES,
					len(stream.response.body) - stream.body_sent,
				)]
				n, e := h2_upgrade_write(stream, part, {})

				if e == nil {
					stream.body_sent += n
					progress = progress || n > 0
				}

				if stream.body_sent < len(stream.response.body) {
					continue
				}
			}

			stream.app_done = true
		} else if !stream.app_done {
			io := h2_upgrade_io(stream)
			result := resume_upgrade(&stream.connection, &io)

			if result == .Done {
				stream.app_done = true
				stream.deadline = time.tick_add(time.tick_now(), parent.runtime.timeouts.response)
				drop_upgrade(&stream.connection)
				progress = true
			}

			if result == .Yield {
				progress = true
			}
		}

		if stream.app_done && !stream.fin_sent {
			empty, allocation := async.owned_allocate(0, connection_storage_allocator(&stream.connection))

			if allocation != nil {
				continue
			}

			e := h2.connection_send_data(&parent.http2.engine, stream.handle, &empty, true)

			if h2_limited(e) {
				async.owned_destroy(&empty)
				continue
			}

			if e != nil {
				async.owned_destroy(&empty)
			}

			stream.fin_sent = e == nil

			if e != nil {
				_ = h2.connection_reset(&parent.http2.engine, stream.handle, .Cancel)
			}
		}

		if stream.fin_sent || stream.app_done {
			stream.connection.response_finished = stream.fin_sent
			h2_upgrade_release(stream)
			progress = true
		}
	}

	return progress
}

h2_upgrade_expired :: proc(stream: ^H2_Upgrade, deadline: async.Deadline) -> bool {
	return deadline.epoch != 0 && async.deadline_after(&stream.parent.runtime.executor, 0).at >= deadline.at
}

h2_upgrade_reset :: proc(stream: ^H2_Upgrade) {
	stream.remote_reset = true
	cancel_request_context(stream.connection.request.cancellation, .Peer_Closed)

	if stream.accepted && stream.headers_sent && !stream.app_done {
		io := h2_upgrade_io(stream)
		// One final serialized callback observes cancellation; the owner retires the
		// stream regardless of whether application code correctly returns Done.
		_ = resume_upgrade(&stream.connection, &io)
	}

	h2_upgrade_release(stream)
}

// Only the parent task touches the engine or socket. A lazy request context owns
// the arena, cancellation, continuation and producer until its own stream ends.
H2_Request :: struct {
	parent:                                                            ^Connection_Task,
	task:                                                              Connection_Task,
	handle:                                                            h2.Stream_Handle,
	receiving, have_length, request_open, ready, headers_sent, failed: bool,
	// The peer has not ended its side of the stream; it may still be sending a
	// body the server has stopped reading (an early 413 or 400).
	body_open:                                                         bool,
	// The response is complete and queued. The request is held while any of
	// its body waits for flow-control credit, so that a peer that grants
	// none meets the response deadline, and given back once the engine has
	// framed it all. A stream whose peer is still sending is reset with
	// NO_ERROR first, after the response is written.
	finishing:                                                         bool,
	expected, limit, body_len, offset, producer_offset:                int,
	body_deadline, response_deadline:                                  time.Tick,
	response:                                                          Response,
}
h2_request_allocator :: proc(task: ^Connection_Task) -> mem.Allocator {
	allocator := async.budget_allocator(task.resource_binding)

	if allocator.procedure == nil {
		allocator = connection_storage_allocator(task)
	}

	return allocator
}
h2_request_find :: proc(parent: ^Connection_Task, handle: h2.Stream_Handle) -> ^H2_Request {
	for request in parent.http2.requests {
		if request != nil && request.handle == handle {
			return request
		}
	}

	return nil
}
h2_request_release :: proc(request: ^H2_Request, success: bool, status: Request_Status) {
	parent := request.parent
	task := &request.task
	session := parent.http2

	if !success {
		cancel_request_context(task.request.cancellation, status)
	}

	task.response_finished = success
	drop_deferred(task)
	drop_response_stream(task)
	discard_request_response(task, &request.response)
	finish_request_context(task)
	observe_finish(task)
	release_task_storage(task)

	for &slot in session.requests {
		if slot == request {
			slot = nil
			break
		}
	}

	h2_remember(session, request.handle)
	session.idle_deadline = time.tick_add(time.tick_now(), parent.runtime.timeouts.idle)
	free(request, session.allocator)
}
h2_request_open :: proc(parent: ^Connection_Task, event: h2.Headers_Event) -> bool {
	session := parent.http2
	slot := -1

	for request, i in session.requests {
		if request == nil {
			slot = i
			break
		}
	}

	if slot < 0 ||
	   session.shutdown ||
	   session.close_deadline != (time.Tick{}) ||
	   server_is_draining(parent.runtime) {
		return false
	}

	request, error := new(H2_Request, session.allocator)

	if error != nil {
		return false
	}

	request.parent = parent
	request.handle = event.stream
	task := &request.task
	task.runtime = parent.runtime
	task.http2 = session
	task.http2_request = request
	task.connection = {
		_task          = task,
		_secure        = true,
		_peer_identity = tls_peer_identity(&parent.connection),
		socket         = net.TCP_Socket(-1),
		_timeouts      = parent.runtime.timeouts,
	}

	if scope_managed(parent.resource_connection) {
		retained, e := async.budget_retain_scope(parent.resource_connection)

		if e != .None {
			free(request, session.allocator)
			return false
		}

		task.resource_connection = retained
	}

	session.requests[slot] = request

	if !start_operation_resources(task) {
		h2_request_release(request, false, .Unavailable)
		return false
	}

	init_connection_arena(task)
	previous_temp := context.temp_allocator
	defer context.temp_allocator = previous_temp
	context.temp_allocator = mem.dynamic_arena_allocator(&task.arena)

	if parent.observed && !parent.observation_finished {
		task.observed = parent.observed
		task.observed_at = parent.observed_at
		task.event = parent.event
		parent.observed = false
		parent.observation_finished = true
	} else {
		observe_start(task)
	}

	if !h2_request_decode(task, event.summary, event.end_stream, event.oversized) {
		_ = h2.connection_reset(&session.engine, event.stream, .Cancel)
		h2_request_release(request, false, .Failed)
	}

	return true
}
h2_request_complete :: proc(task: ^Connection_Task) {
	request := task.http2_request

	if request.failed || !request.request_open || request.ready || task.deferred.poll != nil {
		return
	}

	request.receiving = false
	previous_temp := context.temp_allocator
	defer context.temp_allocator = previous_temp
	context.temp_allocator = task.request.allocator

	if request.have_length && request.body_len != request.expected {
		request.failed = true
		return
	}

	task.request.body = task.request.body[:request.body_len]
	request.response_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.response)
	response := dispatch_request(task)

	if !h2_queue_response(task, response) {
		request.failed = true
	}
}
h2_request_emergency :: proc(task: ^Connection_Task, status: HTTP_Status) -> bool {
	request := task.http2_request
	drop_deferred(task)
	drop_response_stream(task)
	discard_request_response(task, &request.response)

	if request.headers_sent {
		request.failed = true
		return true
	}

	request.response = {
		status = status,
	}

	request.ready = true
	request.receiving = false

	if task.observed {
		task.event.status = status
	}

	if request.response_deadline == (time.Tick{}) {
		request.response_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.response)
	}

	return true
}
h2_queue_response :: proc(task: ^Connection_Task, response: Response) -> bool {
	request := task.http2_request

	if request == nil {
		discarded := response
		discard_request_response(task, &discarded)
		return false
	}

	if resource_pressure(task) {
		discarded := response
		discard_request_response(task, &discarded)
		return h2_request_emergency(task, .Service_Unavailable)
	}

	if deferred_present(response.deferred) {
		if !start_deferred(task, response, &request.parent.task) {
			return false
		}

		request.response_deadline = task.deferred_expires
		return true
	}

	prepared := response
	plain := prepared.body
	content_coding_prepare(&task.request, &prepared, runtime_coding_limit(task.runtime))
	if !charge_replaced_body(task, plain, prepared.body) {
		discard_request_response(task, &prepared)
		return h2_request_emergency(task, .Service_Unavailable)
	}
	if prepared.upgrade.resume != nil ||
	   prepared.upgrade.drop != nil ||
	   prepared.upgrade.data != nil ||
	   prepared.status == .Switching_Protocols {
		discard_request_response(task, &prepared)
		prepared = {
			status = .Not_Implemented,
		}
	}

	if !resource_copy_response(task, &prepared) {
		discard_request_response(task, &prepared)
		return h2_request_emergency(task, .Service_Unavailable)
	}

	if prepared.status == .None {
		prepared.status = .OK
	}

	request.response = prepared
	request.ready = true
	request.response_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.response)

	if task.observed {
		task.event.status = prepared.status
	}

	if stream_present(prepared.stream) {
		request.response.stream = {}

		if !queue_stream_response(task, prepared) {
			return false
		}

		if task.streaming != nil {
			request.response_deadline = task.streaming.expires
		}
	}

	return true
}
h2_request_trailers :: proc(request: ^H2_Request, fields: []async.Hpack_Field) {
	task := &request.task
	allocator := mem.dynamic_arena_allocator(&task.arena)
	trailers, e := make([]Header, len(fields), allocator)

	if e != nil {
		request.failed = true
		return
	}

	for field, i in fields {
		name, nok := h2_clone(field.name, allocator)
		value, vok := h2_clone(field.value, allocator)

		if !nok || !vok {
			request.failed = true
			return
		}

		trailers[i] = {name, value}
	}

	task.request.trailers = trailers
}
// Takes what the stream holds unread into the request's body. A request
// that takes no more (it failed, it was answered early, or the body is over
// its limit) drops it instead, so that the connection's credit comes back.
h2_request_data :: proc(request: ^H2_Request, value: h2.Data_Event) {
	engine := &request.parent.http2.engine
	receive, known := h2.connection_stream_receive(engine, request.handle)
	unread := receive.unread if known else 0
	taken := false

	if unread > 0 && request.receiving && !request.failed {
		if unread > request.limit - request.body_len {
			_ = h2_request_emergency(&request.task, .Content_Too_Large)
		} else {
			// The body's storage follows the bytes actually received. A
			// HEADERS frame alone never commits the whole limit, however
			// large the application sets it.
			switch request_body_reserve(&request.task, request.body_len + unread, request.body_len, request.limit) {
			case .Grown:
				n, error := h2.connection_read(engine, request.handle, request.task.request.body[request.body_len:][:unread])
				request.body_len += n
				taken = error == nil && n == unread

				if request.task.observed {
					request.task.event.bytes_received += u64(n)
				}
				if !taken {
					request.failed = true
				}
			case .Refused:
				// As on HTTP/1.1: the request's budget is spent.
				_ = h2_request_emergency(&request.task, .Service_Unavailable)
			case .Full, .Failed:
				request.failed = true
			}
		}
	}

	if !taken {
		_ = h2.connection_read_drop(engine, request.handle)
	}

	if value.end_stream {
		request.body_open = false
	}

	if value.end_stream && request.receiving {
		h2_request_complete(&request.task)
	}
}
// Headers are copied by the engine before these bounded stack buffers expire.
h2_request_headers :: proc(request: ^H2_Request, trailers: bool) -> h2.Error {
	fields: [H2_FIELD_CAP]async.Hpack_Field
	names: [H2_NAME_SCRATCH]u8
	date_text: [http.DATE_LENGTH]u8
	used, count := 0, 0
	status: [3]u8
	length: [32]u8

	if !trailers {
		status = h2_status_digits(request.response.status)
		fields[0] = {":status", string(status[:]), false}
		count = 1
	}

	headers := request.response.headers

	if trailers {
		headers = request.response.trailers
	}

	if !h2_append_response_fields(fields[:], &count, names[:], &used, headers, trailers) {
		if trailers {
			// Unrepresentable trailers are dropped; the caller then ends with DATA.
			request.response.trailers = nil
			return h2.HTTP2_Error.Limit_Exceeded
		}

		// Too many or too long header names for one field section. The peer gets
		// an ordinary 500 rather than a reset stream.
		_ = h2_request_emergency(&request.task, .Internal_Server_Error)
		status = h2_status_digits(request.response.status)
		fields[0] = {":status", string(status[:]), false}
		count, used = 1, 0
	}

	status_code := request.response.status
	if !trailers &&
	   count < len(fields) &&
	   int(status_code) >= 200 &&
	   status_code != .No_Content &&
	   status_code != .Not_Modified &&
	   (response_body_allowed(status_code, request.task.request.method) || request.task.request.method == .HEAD) {
		size := i64(len(request.response.body))

		if request.task.streaming != nil {
			size = request.task.streaming.producer.content_length
		}
		if size >= 0 {
			fields[count] = {"content-length", strconv.write_int(length[:], size, 10), false}
			count += 1
		}
	}

	if !trailers && count < len(fields) && int(request.response.status) >= 200 {
		dated := false
		for i in 0 ..< count {
			if fields[i].name == "date" {
				dated = true
				break
			}
		}
		if !dated {
			fields[count] = {"date", http.date_format(date_text[:], time.now()), false}
			count += 1
		}
	}

	if trailers {
		return h2.connection_send_trailers(&request.parent.http2.engine, request.handle, fields[:count])
	}

	return h2.connection_send_headers(&request.parent.http2.engine, request.handle, fields[:count], false)
}
h2_request_output :: proc(request: ^H2_Request) -> bool {
	task := &request.task
	engine := &request.parent.http2.engine

	if !request.ready {
		return false
	}

	output, known := h2.connection_stream_output(engine, request.handle)
	if !known {
		// The engine keeps no stream of this handle any more: nothing of a
		// complete response is left to write.
		if request.finishing {
			h2_request_release(request, true, .Completed)
			return true
		}
		return false
	}
	queued := output.chunks + output.frames
	pending := queued > 0 || output.end

	if request.finishing {
		// A frame has its flow-control credit and waits only for the
		// transport, so a response that is framed in full will leave: its
		// request is given back. Body still unframed waits for credit a
		// peer may never give, and is held for the response deadline.
		if output.chunks > 0 || output.end {
			return false
		}
		// RFC 9113 section 8.1: a server that answered before the request
		// was complete may reset the stream with NO_ERROR, so the client
		// stops sending a body that will not be read. The reset follows
		// the response, once that is written.
		if request.body_open {
			if pending {
				return false
			}
			_ = h2.connection_reset(engine, request.handle, .No_Error)
		}
		h2_request_release(request, true, .Completed)
		return true
	}

	// The head of the response waits until what the stream queued is written.
	if pending && !request.headers_sent {
		return false
	}

	if !request.headers_sent {
		error := h2_request_headers(request, false)

		if h2_limited(error) {
			return false
		}

		if error != nil {
			request.failed = true
			return false
		}

		request.headers_sent = true
		return true
	}

	// The body queues ahead of frames that still wait for the wire, so that
	// one write can carry several: a few frames deep, and only while the
	// send pool has room for every stream's next chunk.
	if pending && (output.end || !output.lookahead || queued >= H2_LOOKAHEAD_FRAMES) {
		return false
	}

	source: []u8
	done := !response_body_allowed(request.response.status, task.request.method)

	if !done && task.streaming != nil {
		stream := task.streaming

		// Its timer wakes the connection: the stream is not counted as yielded.
		if !stream.pending && !stream.terminal && !stream_still_waiting(task) {
			step := produce_stream(task)

			if step == .Done {
				request.failed = true
				return false
			}

			if step == .Yield && !stream.pending && !stream.terminal {
				request.parent.http2.yielded = true
			}
		}

		if stream.pending {
			body, ok := async.exchange_body(&stream.exchange)

			if !ok {
				request.failed = true
				return false
			}

			source = body[request.producer_offset:]
		}

		done = stream.terminal
	} else if !done {
		source = request.response.body[request.offset:]
		done = len(source) == 0
	}

	if len(source) > 0 {
		amount := min(len(source), H2_SEND_CHUNK_BYTES)
		chunk, e := async.owned_copy_bounded(source[:amount], H2_SEND_CHUNK_BYTES, request.parent.http2.allocator)

		if e != nil {
			request.failed = true
			return false
		}

		error := h2.connection_send_data(engine, request.handle, &chunk, false)

		if error != nil {
			async.owned_destroy(&chunk)

			if !h2_limited(error) {
				request.failed = true
			}

			return false
		}

		if task.streaming != nil {
			request.producer_offset += amount

			if amount == len(source) {
				request.producer_offset = 0
				task.streaming.pending = false

				context.allocator = request_default_allocator(task)
				if !async.exchange_release_body(&task.streaming.exchange) {
					request.failed = true
				}
			}
		} else {
			request.offset += amount
		}

		return true
	}

	if !done {
		return false
	}

	if len(request.response.trailers) > 0 {
		error := h2_request_headers(request, true)

		if h2_limited(error) {
			return false
		}

		if error != nil {
			request.failed = true
			return false
		}
	} else {
		empty, allocation := async.owned_copy_bounded(nil, 0, request.parent.http2.allocator)

		if allocation != nil {
			request.failed = true
			return false
		}

		// A zero-byte DATA FIN has no payload backing and consumes no body credit.
		error := h2.connection_send_data(engine, request.handle, &empty, true)

		if error != nil {
			async.owned_destroy(&empty)

			if !h2_limited(error) {
				request.failed = true
			}

			return false
		}
	}

	if request.response.close_connection {
		h2_shutdown(request.parent)
	}

	request.finishing = true

	return true
}
h2_requests_pump :: proc(parent: ^Connection_Task) -> bool {
	previous_temp := context.temp_allocator
	defer context.temp_allocator = previous_temp
	session := parent.http2
	progress := false
	count := len(session.requests)

	for i in 0 ..< count {
		index := (session.cursor + i) % count
		request := session.requests[index]

		if request == nil {
			continue
		}

		task := &request.task
		context.temp_allocator = mem.dynamic_arena_allocator(&task.arena)
		if task.deferred.poll != nil && !request.failed {
			response, result := poll_deferred(task)
			switch result {
			case .Waiting:
			case .Ready:
				if !h2_queue_response(task, response) {
					request.failed = true
				}
				progress = true
			case .Cancelled, .Failed, .Invalid:
				request.failed = true
			}
		} else {
			deadline := request.body_deadline if request.receiving else request.response_deadline
			if deadline_expired(deadline) {
				cancel_request_context(task.request.cancellation, .Deadline)
				request.failed = true
			}
			if request_cancelled(task.request.cancellation) {
				request.failed = true
			}
		}

		if request.failed {
			_ = h2.connection_reset(&session.engine, request.handle, .Cancel)
			h2_request_release(request, false, .Failed)
			progress = true
			continue
		}

		// Head, body and end of a response are steps of their own. Taking
		// what is ready of them in one pass lets one write carry them all;
		// a step that releases the request clears its slot.
		for _ in 0 ..< H2_LOOKAHEAD_FRAMES + 2 {
			if session.requests[index] != request || !h2_request_output(request) {
				break
			}
			progress = true
		}
	}

	if count > 0 {
		session.cursor = (session.cursor + 1) % count
	}

	return progress
}
// Gives back the requests whose responses the engine has framed in full.
// Run after the engine was pumped, so that a response queued in this pass
// frees its request, and its stream is reaped, before the write.
h2_requests_finish :: proc(parent: ^Connection_Task) -> bool {
	session := parent.http2
	released := false

	for request in session.requests {
		if request != nil && request.finishing && !request.failed && h2_request_output(request) {
			released = true
		}
	}

	return released
}
// oversized: the engine decoded and dropped a head over the header list
// limits, so summary is empty and the request is answered 431.
h2_request_decode :: proc(task: ^Connection_Task, summary: h2.Header_Summary, end_stream: bool, oversized := false) -> bool {
	session := task.http2_request
	session.body_open = !end_stream

	if task.observation_finished {
		task.observed = false
		task.observation_finished = false
		task.response_finished = false
		task.event = {}
		observe_start(task)
	}

	allocator := mem.dynamic_arena_allocator(&task.arena)
	method, method_ok := h2_clone(summary.method, allocator)
	path_raw, path_ok := h2_clone(summary.path, allocator)
	authority, authority_ok := h2_clone(summary.authority, allocator)

	if !method_ok || !path_ok || !authority_ok {
		session.failed = true
		return false
	}

	path, query := path_raw, ""

	if mark := strings.index(path, "?"); mark >= 0 {
		query = path[mark + 1:]
		path = path[:mark]
	}

	regular := 0
	has_host := false

	for field in summary.fields {
		if len(field.name) == 0 || field.name[0] == ':' || field.name == "cookie" {
			continue
		}
		if strings.equal_fold(field.name, "host") {
			has_host = true
		}
		regular += 1
	}

	if !has_host && authority != "" {
		regular += 1
	}

	cookie, has_cookie, cookie_ok := cookie_crumbs_join(summary.fields, allocator)

	if !cookie_ok {
		session.failed = true
		return false
	}

	if has_cookie {
		regular += 1
	}

	if regular > REQUEST_HEADER_COUNT_LIMIT {
		observe_failure(task, .Protocol_Error)
		return false
	}

	headers, header_error := make([]Header, regular, allocator)

	if header_error != nil {
		session.failed = true
		return false
	}

	index := 0

	for field in summary.fields {
		if len(field.name) == 0 || field.name[0] == ':' || field.name == "cookie" {
			continue
		}
		name, name_ok := h2_clone(field.name, allocator)
		value, value_ok := h2_clone(field.value, allocator)

		if !name_ok || !value_ok {
			session.failed = true
			return false
		}

		headers[index] = {name, value}
		index += 1
	}

	if !has_host && authority != "" {
		headers[index] = {"host", authority}
		index += 1
	}

	if has_cookie {
		headers[index] = {"cookie", cookie}
		index += 1
	}

	limit := REQUEST_BODY_LIMIT
	request := Request {
		resources         = task.resource_operation,
		backing_allocator = h2_request_allocator(task),
		allocator         = allocator,
		method            = received_method(method),
		method_text       = method,
		path              = path,
		query             = query,
		version           = "HTTP/2",
		headers           = headers[:index],
		request_id        = task.event.request_id,
		_observe          = task.observed,
	}

	task.request = request
	task.request.authority = header_value(&task.request, "Host")

	if task.runtime.config.request_body_limit != nil {
		limit = task.runtime.config.request_body_limit(&task.request)
	}

	if limit < 0 {
		observe_failure(task, .Protocol_Error)
		return false
	}

	expected := 0
	have_length := false

	if oversized {
		observe_failure(task, .Protocol_Error)
		return h2_request_emergency(task, .Request_Header_Fields_Too_Large)
	}

	if !h2_target_valid(path) {
		observe_failure(task, .Protocol_Error)
		return h2_request_emergency(task, .Bad_Request)
	}

	if length, present := summary.content_length.?; present {
		if length > u64(max(int)) || int(length) > limit {
			observe_failure(task, .Protocol_Error)
			return h2_request_emergency(task, .Content_Too_Large)
		}

		expected = int(length)
		have_length = true
	}

	capacity := expected if have_length else limit

	task.request.has_content_length = have_length
	task.request.content_length = expected
	session.have_length = have_length
	session.expected = expected
	session.limit = capacity
	session.body_len = 0
	session.request_open = true
	session.receiving = !end_stream
	duration := body_timeout(task.runtime.timeouts, expected if have_length else 0)
	session.body_deadline = time.tick_add(time.tick_now(), duration)
	if task.observed {
		task.event.method = method
	}
	if end_stream {
		h2_request_complete(task)
	}

	return true
}
