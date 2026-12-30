package saba_core

import http3 "shared:async/http/v3"
import http "shared:async/http"
import rt "base:runtime"
import "core:mem"
import "core:net"
import "core:strings"
import "core:strconv"
import "core:sync"
import "core:sys/posix"
import "core:time"
import async "shared:async"

// Optional UDP listener on the ordinary server runtime. Credentials are borrowed
// until serve returns. TCP and UDP endpoints are deliberately independent.
Http3_Config :: struct {
	request_phases:          Http3_Phase_Config,
	idle:                    http3.Idle_Config,
	handshake_timeout:       time.Duration,
	// Native H3 pending-handler budget, starting at first request bytes and
	// again whenever body bytes are taken, so it does not bound a whole upload
	// (body_min_rate does). Zero
	// selects 30s; unset phase policy closes the connection on expiry. An enabled
	// phase policy instead expires only this request.
	// With unset phase policy it also bounds CONNECT closing grace. This is not a header/body
	// receive or response-transmission phase deadline.
	request_timeout:         time.Duration,
	// Connection table size. Zero selects the library table (32).
	max_connections:         int,
	// Bounds of one request's field section. Zero selects the HTTP/1 field
	// count (REQUEST_HEADER_COUNT_LIMIT) and the request head bound the other
	// protocols take (REQUEST_HEADER_LIMIT, 16 KiB). A request over either is
	// answered 431.
	max_request_fields:      int,
	max_request_field_bytes: int,
	// Connections one address may hold at once. Zero selects
	// HTTP3_CONNECTIONS_PER_ADDRESS; a value of max_connections or more lifts
	// the limit.
	max_connections_per_address: int,
	// Without retry tokens, zero lets the listener keep its own Retry key and
	// challenge new connections while the table is under pressure. Negative
	// turns Retry off. With retry tokens, connections are admitted without the
	// Retry round trip while fewer than retry_above are held, and challenged
	// once the table is that full. Zero selects half the table.
	// retry_every_connection challenges every new connection instead.
	retry_above:             int,
	retry_every_connection:  bool,
	// The UDP receive buffer the listener asks its socket for, in bytes. A
	// burst of handshakes that arrives while the listener is busy waits
	// there, and what does not fit is dropped. Zero asks for 4 MiB
	// (http3.LISTENER_RECEIVE_BUFFER); http3.LISTENER_RECEIVE_BUFFER_OFF keeps
	// the system's default. The system caps the request (net.core.rmem_max on
	// Linux, about 208 KiB unless raised) and a refusal is not an error.
	receive_buffer_bytes:    int,
	// Request streams one connection may have open at once. Zero selects
	// http3.REQUEST_STREAMS (100). At most http3.MAX_REQUEST_STREAMS.
	max_request_streams:     int,
	// How long an established connection may hold no open request. Zero
	// follows the idle timeout, so PINGs do not keep a quiet connection.
	// Negative turns the rule off.
	request_idle_timeout:    time.Duration,
	// How long an established connection accepts new requests. Zero is off.
	max_connection_duration: time.Duration,
	// Octets a second a peer must take of a response once response_rate_grace
	// has passed. Zero selects http3.RESPONSE_MIN_RATE (500) after
	// http3.RESPONSE_RATE_GRACE (20s). Negative turns the rule off. Tunnels
	// are exempt.
	response_min_rate:       int,
	response_rate_grace:     time.Duration,
	// Octets a second a peer must send of a request body once body_rate_grace
	// has passed. Only the time the server waits for octets counts. Zero
	// selects http3.BODY_MIN_RATE (500) after http3.BODY_RATE_GRACE (20s).
	// Negative turns the rule off.
	body_min_rate:           int,
	body_rate_grace:         time.Duration,
	// Peer-provoked work that serves no request: a reset before the response
	// is done, and a request turned away because every stream is taken. Zero
	// selects http3.UNPRODUCTIVE_FRAMES (200), refilled at
	// http3.UNPRODUCTIVE_REFILL (50) a second. Negative turns the budget off.
	unproductive_frames:     int,
	unproductive_refill:     int,
	// Never answer expect: 100-continue. Zero still sends 100 Continue.
	no_continue:             bool,
	// Decides at the request's headers: its body, trailers and cancellation are
	// not there yet.
	early_request_policy:    proc(_: rawptr, _: ^Request) -> bool,
	early_request_data:      rawptr,
	reset:                   ^async.QUIC_Reset_Secrets,
	enable_connect_protocol: bool,
	tickets:                 ^async.Server_Ticket_Config,
	disable_tickets:         bool,
	ecn:                     bool,
	client_auth:             ^async.Client_Auth_Config,
	qpack:                   http3.Qpack_Config,
	retry:                   ^async.QUIC_Retry_Tokens,
	enabled:                 bool,
	endpoint:                net.Endpoint,
	// Borrowed until the listener closes. One of this slice and get_certificate.
	certificates:            []^async.Certificate,
	get_certificate:         async.Get_Certificate,
	get_certificate_user:    rawptr,
	handler:                 Handler,
	handler_data:            rawptr,
	// Legacy response representation limit; zero uses the transport finite cap.
	max_body:                int,
	// The most any request body may have, whatever Server.request_body_limit
	// allows. Zero selects 8 MiB (async.HTTP_DEFAULT_MAX_BODY_SIZE).
	max_request_body:        int,
}

// Connections one client address may hold at once unless configured.
HTTP3_CONNECTIONS_PER_ADDRESS :: 8

// The listener limits a configuration selects, zero values resolved.
Http3_Limits :: struct {
	max_connections:             int,
	max_request_fields:          int,
	max_request_field_bytes:     int,
	max_connections_per_address: int,
	retry_above:                 int,
}

http3_limits_valid :: proc(config: Http3_Config) -> bool {
	table := config.max_connections if config.max_connections > 0 else http3.LISTENER_CONNECTIONS
	return(
		config.max_connections >= 0 &&
		config.max_connections <= http3.MAX_LISTENER_CONNECTIONS &&
		config.max_request_fields >= 0 &&
		config.max_request_fields <= http3.MAX_REQUEST_FIELDS &&
		config.max_request_field_bytes >= 0 &&
		config.max_request_field_bytes <= http3.MAX_REQUEST_FIELD_BYTES &&
		config.max_connections_per_address >= 0 &&
		(config.retry_above >= 0 || config.retry == nil) &&
		config.retry_above <= table &&
		!(config.retry_every_connection && config.retry_above > 0) &&
		config.max_request_streams >= 0 &&
		config.max_request_streams <= http3.MAX_REQUEST_STREAMS &&
		config.max_connection_duration >= 0 &&
		config.response_rate_grace >= 0 &&
		config.body_rate_grace >= 0 &&
		config.unproductive_refill >= 0 &&
		config.unproductive_refill <= http3.MAX_UNPRODUCTIVE_REFILL &&
		http3.receive_buffer_valid(config.receive_buffer_bytes) \
	)
}

http3_limits :: proc(config: Http3_Config) -> Http3_Limits {
	limits := Http3_Limits {
		max_connections             = config.max_connections,
		max_request_fields          = config.max_request_fields,
		max_request_field_bytes     = config.max_request_field_bytes,
		max_connections_per_address = config.max_connections_per_address,
	}
	table := config.max_connections if config.max_connections > 0 else http3.LISTENER_CONNECTIONS

	if limits.max_request_fields == 0 {
		limits.max_request_fields = min(REQUEST_HEADER_COUNT_LIMIT, http3.MAX_REQUEST_FIELDS)
	}

	if limits.max_request_field_bytes == 0 {
		limits.max_request_field_bytes = max(REQUEST_HEADER_LIMIT, http3.REQUEST_FIELD_BYTES)
	}

	if limits.max_connections_per_address == 0 {
		limits.max_connections_per_address = HTTP3_CONNECTIONS_PER_ADDRESS
	}

	// At or above the table size the limit can never bind.
	if limits.max_connections_per_address >= table {
		limits.max_connections_per_address = 0
	}

	if config.retry != nil && !config.retry_every_connection {
		limits.retry_above = config.retry_above if config.retry_above > 0 else max(table / 2, 1)
	}

	return limits
}

// The listener values handed to the engine. Zero selects the engine's rule.
// A negative retry_above, request_idle_timeout, response_min_rate or
// unproductive_frames turns that rule off. With retry tokens, retry_above is
// the resolved threshold (half the table unless the caller set one, or zero
// when every connection is challenged).
http3_listener_policy :: proc(
	config: Http3_Config,
) -> (
	retry_above: int,
	request_idle_timeout: time.Duration,
	response_min_rate: int,
	unproductive_frames: int,
) {
	retry_above = config.retry_above
	if config.retry != nil {
		retry_above = http3_limits(config).retry_above
	}

	return retry_above, config.request_idle_timeout, config.response_min_rate, config.unproductive_frames
}

Http3 :: struct {
	live:     http3.Server,
	config:   Http3_Config,
	// Standalone users must serialize step/close on this runtime's task. serve
	// wires these internally; applications normally use Server.http3 instead.
	runtime:  ^Server_Runtime,
	task:     async.Task,
	calls:    int,
	rejected: bool,
	_pending: bool,
	// A duplicate of the listener's socket that the runtime watches for the
	// task, so the task sleeps until a datagram or a timer needs a step.
	// _polled: the socket could not be watched, and the task steps every
	// millisecond as it used to.
	_watch:   async.Datagram_Socket,
	_watched: bool,
	_polled:  bool,
	// Turns in a row that found a listener timer already due.
	_due:     int,
	// Set during a step by a handler that has more to do than the step gave
	// it room for: the listener steps again at once.
	_again:   bool,
	// Turns the listener's task has run. An idle listener takes none.
	_turns:   u64,
}

// A timer the step left due is served by the next step. One that stays due
// for this many turns is polled a millisecond apart instead.
HTTP3_DUE_YIELDS :: 8

Http3_Request :: struct {
	owner:                              ^Http3,
	connection:                         Connection_Task,
	response:                           Response,
	ready, failed, initialized, coding: bool,
	// The request body is being taken, up to connection.body_target.
	receiving:                          bool,
	offset:                             int,
	// The body `coding` replaced, kept so the owner can charge it after the
	// worker installs the encoded bytes.
	coding_plain:                       []u8,
}

http3_listen :: proc(state: ^Http3) -> (port: int, ok: bool) {
	if state == nil ||
	   !state.config.enabled ||
	   state.runtime == nil ||
	   (len(state.config.certificates) == 0 && state.config.get_certificate == nil) {
		return 0, false
	}

	if !http3_phases_valid(state.config.request_phases) ||
	   !timeout_in_range(state.config.request_timeout) ||
	   !http3_limits_valid(state.config) {
		return 0, false
	}

	if state.config.client_auth == nil && state.runtime.config.tls != nil {
		state.config.client_auth = state.runtime.config.tls.client_auth
	}

	if state.config.disable_tickets {
		state.config.tickets = nil
	} else if state.config.tickets == nil && state.runtime.config.tls != nil {
		state.config.tickets = state.runtime.config.tls.tickets
	}

	if state.config.handler == nil {
		state.config.handler = state.runtime.config.handler
		state.config.handler_data = state.runtime.config.handler_data
	}

	if state.config.handler == nil {
		return 0, false
	}
	early_policy: http3.Early_Request_Policy

	if state.config.early_request_policy != nil {
		early_policy = http3_allow_early
	}

	limits := http3_limits(state.config)
	retry_above, request_idle_timeout, response_min_rate, unproductive_frames :=
		http3_listener_policy(state.config)
	state.live.config = {
		request_phases          = http3_phase_policy(state.config.request_phases, state.runtime.timeouts),
		request_timeout         = state.config.request_timeout,
		idle                    = state.config.idle,
		handshake_timeout       = state.config.handshake_timeout,
		early_request_policy    = early_policy,
		early_request_data      = state,
		reset                   = state.config.reset,
		enable_connect_protocol = state.config.enable_connect_protocol,
		tickets                 = state.config.tickets,
		ecn                     = state.config.ecn,
		client_auth             = state.config.client_auth,
		qpack                   = state.config.qpack,
		retry                   = state.config.retry,
		endpoint                = state.config.endpoint,
		certificates            = state.config.certificates,
		get_certificate         = state.config.get_certificate,
		get_certificate_user    = state.config.get_certificate_user,
		on_request              = http3_poll,
		on_request_user         = state,
		on_request_release      = http3_release,
		max_connections         = limits.max_connections,
		max_request_body        = state.config.max_request_body,
		max_request_fields      = limits.max_request_fields,
		max_request_field_bytes = limits.max_request_field_bytes,
		max_connections_per_address = limits.max_connections_per_address,
		max_request_streams     = state.config.max_request_streams,
		retry_above             = retry_above,
		request_idle_timeout    = request_idle_timeout,
		max_connection_duration = state.config.max_connection_duration,
		response_min_rate       = response_min_rate,
		response_rate_grace     = state.config.response_rate_grace,
		body_min_rate           = state.config.body_min_rate,
		body_rate_grace         = state.config.body_rate_grace,
		unproductive_frames     = unproductive_frames,
		unproductive_refill     = state.config.unproductive_refill,
		no_continue             = state.config.no_continue,
		receive_buffer_bytes    = state.config.receive_buffer_bytes,
	}

	// One process-wide offload lane for dynamic response coding. Joining it is
	// not legal on the listener task, which is where this listener is retired.
	sync.once_do(&http3_coding_once, http3_coding_pool_start)
	if !http3_coding_pool_ready {
		return 0, false
	}

	port, ok = http3.listener_listen(&state.live)
	if ok {
		state.config.endpoint.port = port
	}

	return
}

http3_resume :: proc(data: rawptr) -> async.Resume_Result {
	state := cast(^Http3)data
	sync.atomic_add(&state._turns, 1)
	if async.cancelled(&state.task) {
		return .Done
	}
	if server_is_draining(state.runtime) {
		http3.listener_drain(&state.live)
	}
	// Protect admitted transport work while step may create/release a request.
	// Drain reads only this atomic snapshot, never mutable QUIC state.
	sync.atomic_store(&state._pending, true)

	state._again = false
	alive, drained := http3.listener_step_drained(&state.live)
	if !alive {
		state.runtime.listener_failed = true
		shutdown_runtime(state.runtime)
		return .Done
	}

	sync.atomic_store(&state._pending, http3.listener_pending(&state.live))
	if server_is_draining(state.runtime) && !sync.atomic_load(&state._pending) {
		async.wake(&state.runtime.executor, &state.runtime.accept_task)
	}

	// The step stopped with datagrams still queued, or a handler asked for
	// another one: step again before waiting.
	if !drained || state._again {
		return .Yield
	}

	return http3_wait(state)
}

// Ends a turn of the listener task. Everything the listener waits for wakes
// the task by itself: a datagram, or room for one the socket refused, through
// the watched socket; a QUIC, request or handshake timer through the wait's
// deadline; a deferred response through its signal; the server's drain
// through its wake; and a tunnel or stream producer through the timer it
// armed while it was polled this turn, which this wait leaves in place. A
// producer or tunnel with more to do now never gets here: http3_resume steps
// again for it.
http3_wait :: proc(state: ^Http3) -> async.Resume_Result {
	executor := &state.runtime.executor

	if !state._watched && !state._polled {
		state._watched = http3_watch(state)
		state._polled = !state._watched
	}

	if state._watched {
		wait, armed, write := http3.listener_next_wait(&state.live)

		// The socket refused a datagram. Its readiness says when it takes one
		// again, where the refusal came from a full send buffer; a refusal
		// from further down (ENOBUFS) is followed by no such event, so the
		// datagram is also offered again a millisecond from now.
		if write && (!armed || wait > time.Millisecond) {
			wait, armed = time.Millisecond, true
		}

		if armed && wait <= 0 {
			if state._due < HTTP3_DUE_YIELDS {
				state._due += 1
				return .Yield
			}
			wait = time.Millisecond
		} else {
			state._due = 0
		}

		deadline: async.Deadline
		if armed {
			deadline = async.deadline_after(executor, wait)
		}

		waited := async.wait_datagram(state._watch, true, write, deadline)
		if waited == .Pending {
			return .Waiting
		}
		if waited == nil || waited == .Deadline_Exceeded {
			// Readable or writable, or a timer is due: step again.
			return .Yield
		}

		// The socket cannot be waited on any more: poll it from here on.
		_ = async.close(state._watch)
		state._watch = {}
		state._watched, state._polled = false, true
	}

	// Never replace an earlier stream or deferred watchdog.
	error := async.sleep_until_earlier(executor, async.deadline_after(executor, time.Millisecond))

	return .Waiting if error == .Pending else .Yield
}

// Hands the runtime a close-on-exec duplicate of the listener's socket to
// watch: the runtime owns and closes what it watches, and the listener keeps
// reading its own descriptor.
http3_watch :: proc(state: ^Http3) -> bool {
	socket, bound := http3.listener_socket(&state.live)
	if !bound {
		return false
	}

	duplicate := posix.fcntl(posix.FD(socket), .DUPFD_CLOEXEC, i32(0))
	if duplicate < 0 {
		return false
	}

	watch, error := async.adopt_udp(&state.runtime.executor, &state.task, net.UDP_Socket(duplicate))
	if error != nil {
		return false
	}

	state._watch = watch
	return true
}
http3_retire :: proc(data: rawptr) {
	state := cast(^Http3)data
	// Owner-only: runs from the listener's retirement callback, after all
	// running application callbacks have returned.
	http3.listener_close(&state.live)
	sync.atomic_store(&state._pending, false)
}

http3_create_request :: proc(owner: ^Http3, wire: ^http3.Server_Request) -> ^Http3_Request {
	state, error := new(Http3_Request, rt.heap_allocator())
	if error != nil {
		return nil
	}
	state.owner = owner
	task := &state.connection
	task.runtime = owner.runtime
	task.connection = {
		_task          = task,
		_secure        = true,
		_peer_identity = wire.peer_identity,
		socket         = net.TCP_Socket(-1),
		_timeouts      = owner.runtime.timeouts,
	}

	if !start_connection_resources(task) {
		finish_operation_resources(task)
		async.budget_release_scope(&task.resource_connection)
		free(state, rt.heap_allocator())
		return nil
	}

	init_connection_arena(task)
	allocator := mem.dynamic_arena_allocator(&task.arena)
	task.request = {
		resources          = task.resource_operation,
		backing_allocator  = async.budget_allocator(task.resource_binding),
		allocator          = allocator,
		method             = received_method(wire.method),
		method_text        = wire.method,
		path               = wire.target,
		version            = "HTTP/3",
		protocol           = wire.protocol,
		early_data         = wire.early,
	}

	headers, he := make([]Header, len(wire.headers) + 2, allocator)
	cookie, has_cookie, cookie_ok := cookie_crumbs_join(wire.headers, allocator)

	if he != nil || !cookie_ok {
		state.failed = true
	} else {
		count := 0

		for field in wire.headers {
			// HTTP3 :authority is the target authority. A legacy Host field cannot
			// override it when an application reads its ordinary header view.
			if wire.authority != "" && strings.equal_fold(field.name, "host") {
				continue
			}

			// Cookie crumbs arrive as one joined field below.
			if field.name == "cookie" {
				continue
			}

			headers[count] = {field.name, field.value}
			count += 1
		}

		if wire.authority != "" {
			headers[count] = {"host", wire.authority}
			count += 1
		}

		if has_cookie {
			headers[count] = {"cookie", cookie}
			count += 1
		}

		task.request.headers = headers[:count]
		task.request.authority = header_value(&task.request, "Host")
	}

	// The wire layer holds the body to a length its client declared.
	if length, ok := strconv.parse_int(header_value(&task.request, "content-length"), 10); ok && length >= 0 {
		task.request.content_length, task.request.has_content_length = length, true
	}

	if task.request.backing_allocator.procedure == nil {
		task.request.backing_allocator = rt.heap_allocator()
	}

	if at := strings.index_byte(wire.target, '?'); at >= 0 {
		task.request.path, task.request.query = wire.target[:at], wire.target[at + 1:]
	}

	sync.lock(&owner.runtime.observability_mutex)
	owner.runtime.next_request_id += 1
	task.request.request_id = owner.runtime.next_request_id
	sync.unlock(&owner.runtime.observability_mutex)

	sync.atomic_add(&owner.runtime.active_connections, 1)
	owner.calls += 1

	return state
}

Http3_Body :: enum {
	// The whole body is in request.body, and the trailers beside it.
	Whole,
	Waiting,
	// The request is answered without the handler: state.response is set.
	Answered,
	Failed,
}

// Sizes the body from the application's limit before any of it is taken.
http3_body_begin :: proc(state: ^Http3_Request) -> Http3_Body {
	task := &state.connection
	request := &task.request
	limit := REQUEST_BODY_LIMIT

	if task.runtime.config.request_body_limit != nil {
		limit = task.runtime.config.request_body_limit(request)
	}

	if limit < 0 || request.content_length > limit {
		return http3_body_answer(state, .Content_Too_Large)
	}

	task.body_target = request.content_length if request.has_content_length else limit
	state.receiving = true

	return .Whole
}

// Takes what the stream holds of the body. Storage follows the octets that
// arrived and is charged to the request, as on HTTP/1.1 and HTTP/2.
http3_body_take :: proc(state: ^Http3_Request, wire: ^http3.Server_Request) -> Http3_Body {
	task := &state.connection
	request := &task.request

	// Only a request a test built has no connection, and so no body.
	for wire.live != nil {
		taken, status := http3.request_body_read(wire, request.body[task.body_used:])
		task.body_used += taken

		switch status {
		case .Chunk:
			if task.body_used < len(request.body) {
				continue
			}
		case .Pending:
			// The first read with room for octets sends the 100 (Continue) a
			// client may be waiting for.
			if len(request.body) > 0 || task.body_target == 0 {
				return .Waiting
			}
		case .Done:
			return http3_body_finish(state, wire)
		case .Refused:
			return http3_body_answer(state, wire.refusal)
		case .Failed:
			return .Failed
		}

		if taken > 0 {
			// The storage is full, which may be all there is: ask before growing.
			continue
		}

		switch request_body_grow(task) {
		case .Grown:
		case .Full:
			return http3_body_answer(state, .Content_Too_Large)
		case .Refused:
			// As on HTTP/1.1: the request's budget is spent.
			return http3_body_answer(state, .Service_Unavailable)
		case .Failed:
			return .Failed
		}
	}

	return http3_body_finish(state, wire)
}

http3_body_finish :: proc(state: ^Http3_Request, wire: ^http3.Server_Request) -> Http3_Body {
	request := &state.connection.request
	state.receiving = false
	request.body = request.body[:state.connection.body_used]
	request.content_length, request.has_content_length = len(request.body), true
	trailers, error := make([]Header, len(wire.trailers), request.allocator)

	if error != nil {
		return .Failed
	}

	for field, i in wire.trailers {
		trailers[i] = {field.name, field.value}
	}
	request.trailers = trailers

	return .Whole
}

http3_body_answer :: proc(state: ^Http3_Request, status: HTTP_Status) -> Http3_Body {
	state.receiving = false
	// Nobody reads the refused body, and the answer needs room in the budget it
	// may have filled.
	release_request_body(&state.connection)
	state.response = {
		status = status,
	}
	state.ready = true

	return .Answered
}

http3_poll :: proc(user: rawptr, wire: ^http3.Server_Request, out: ^http3.Server_Response) -> http3.Response_Status {
	owner := cast(^Http3)user
	state := cast(^Http3_Request)wire.user_data

	if state == nil {
		state = http3_create_request(owner, wire)
		if state == nil {
			return .Failed
		}
		wire.user_data = state
	}

	task := &state.connection
	task.request.early_data = wire.early
	context.logger = owner.runtime.logger
	context.temp_allocator = mem.dynamic_arena_allocator(&task.arena)
	if state.failed || (task.deferred.poll == nil && request_cancelled(task.request.cancellation)) {
		return .Failed
	}

	// The wire layer calls at the headers and again whenever octets arrive. The
	// handler runs once the whole body is here, as on the other protocols.
	if !state.initialized && !state.ready && task.request.protocol == "" {
		body := Http3_Body.Whole
		if !state.receiving {
			body = http3_body_begin(state)
		}
		if body == .Whole {
			body = http3_body_take(state, wire)
		}

		switch body {
		case .Whole, .Answered:
		case .Waiting:
			return .Pending
		case .Failed:
			state.failed = true
			return .Failed
		}
	}

	if !state.initialized && !state.ready {
		state.initialized = true
		response: Response

		if task.request.protocol != "" && task.request.protocol != "websocket" {
			response = {
				status = .Not_Implemented,
			}
		} else {
			// handler_timeout starts here: the upload does not run it down.
			if !begin_request_context(task) {
				state.failed = true
				return .Failed
			}
			response = call_request_handler(task, owner.config.handler, owner.config.handler_data)
		}

		if deferred_present(response.deferred) {
			if !start_deferred(task, response, &owner.task) {
				state.failed = true
				return .Failed
			}
		} else if !http3_coding_follow(owner, state, &response) {
			state.failed = true
			return .Failed
		}
	}

	for !state.ready {
		polled, result := poll_deferred(task)
		switch result {
		case .Waiting:
			_ = async.sleep_until_earlier(&owner.runtime.executor, task.deferred_deadline)
			return .Pending
		case .Cancelled, .Failed:
			state.failed = true
			return .Failed
		case .Invalid:
			state.response = {status = .Not_Implemented}
			state.ready = true
		case .Ready:
			if !http3_coding_follow(owner, state, &polled) {
				state.failed = true
				return .Failed
			}
		}
	}

	response := &state.response

	if handled, status := http3_upgrade_response(owner, wire, state, out); handled {
		return status
	}

	if response.upgrade.data != nil ||
	   response.upgrade.resume != nil ||
	   response.upgrade.drop != nil ||
	   response.status == .Switching_Protocols {
		// TCP upgrades have no HTTP3 transport. Reject explicitly and release their
		// transferred ownership through the ordinary response disposal path.
		discard_request_response(task, response)
		response^ = {
			status = .Not_Implemented,
		}
	}

	if response.status == .None {
		response.status = .OK
	}

	// The encoded body is already installed. Charge the plain heap block it
	// replaced before Content-Length is taken from the bytes about to be sent.
	// A refused charge must not send those bytes.
	if state.coding && !charge_replaced_body(task, state.coding_plain, response.body) {
		discard_request_response(task, response)
		response^ = {
			status = .Service_Unavailable,
		}
	}

	if owner.config.max_body > 0 && len(response.body) > owner.config.max_body {
		owner.rejected = true
		return .Failed
	}

	if stream_present(response.stream) && owner.config.max_body > 0 {
		if response.stream.max_body_bytes == 0 || response.stream.max_body_bytes > i64(owner.config.max_body) {
			response.stream.max_body_bytes = i64(owner.config.max_body)
		}
	}

	if !resource_copy_response(task, response) {
		return .Failed
	}
	out.status = response.status
	headers, he := make([]http3.Field, len(response.headers) + 2, task.request.allocator)
	if he != nil {
		return .Failed
	}

	// The wire layer resets the stream of a response section it cannot send.
	// Drop connection-specific fields as HTTP/2 does and turn what is known to
	// be unrepresentable into an ordinary 500 instead. Encoded size is the wire
	// layer's to judge: only it knows what the QPACK tables and Huffman save.
	count := 0
	representable := int(response.status) >= 200 && int(response.status) <= 599

	for field in response.headers {
		name, error := strings.to_lower(field.name, task.request.allocator)
		if error != nil {
			return .Failed
		}
		if http3_skip_response_header(name) {
			continue
		}
		value := http.header_value_trim(field.value)
		if !http3_field_valid(name, value) {
			representable = false
			break
		}
		headers[count] = {
			name          = name,
			value         = value,
			never_indexed = response_field_sensitive(name),
		}
		count += 1
	}

	status := response.status
	length_allowed := int(status) >= 200 && status != .No_Content && status != .Not_Modified &&
		(response_body_allowed(status, task.request.method) || task.request.method == .HEAD)

	if representable && length_allowed {
		length := i64(len(response.body))
		if stream_present(response.stream) {
			length = response.stream.content_length
		}

		if length >= 0 {
			date_present := false
			for i in 0 ..< count {
				if headers[i].name == "date" {
					date_present = true
					break
				}
			}
			reserve_date := int(status) >= 200 && !date_present
			required := 1
			if reserve_date {
				required += 1
			}
			if count + required > HTTP3_RESPONSE_FIELDS {
				representable = false
			} else {
				storage, error := make([]u8, 32, task.request.allocator)
				if error != nil {
					return .Failed
				}
				headers[count] = {
					name  = "content-length",
					value = strconv.write_int(storage, length, 10),
				}
				count += 1
			}
		}
	}

	// A final response carries Date unless the handler set one. A section that
	// is already full keeps the handler's fields and leaves Date off only when
	// no length is sent (204, 304 or an unknown length); otherwise the
	// reservation above already made such a response a 500.
	if representable && int(status) >= 200 && count < HTTP3_RESPONSE_FIELDS {
		dated := false
		for i in 0 ..< count {
			if headers[i].name == "date" {
				dated = true
				break
			}
		}
		if !dated {
			storage, date_error := make([]u8, http.DATE_LENGTH, task.request.allocator)
			if date_error != nil {
				return .Failed
			}
			headers[count] = {
				name  = "date",
				value = http.date_format(storage, time.now()),
			}
			count += 1
		}
	}

	if !representable || count > HTTP3_RESPONSE_FIELDS {
		discard_request_response(task, response)
		response^ = {
			status = .Internal_Server_Error,
		}
		out.status = response.status
		count = 0
	}

	out.headers = headers[:count]
	trailers, te := make([]http3.Field, len(response.trailers), task.request.allocator)

	if te != nil {
		return .Failed
	}

	kept := 0
	for field in response.trailers {
		name, error := strings.to_lower(field.name, task.request.allocator)

		if error != nil {
			return .Failed
		}
		value := http.header_value_trim(field.value)
		if trailer_field_forbidden(name) {
			continue
		}

		if !http.header_name_valid(name) || !http.header_value_valid(value) {
			kept = 0
			break
		}

		if kept == H2_FIELD_CAP {
			kept = 0
			break
		}

		trailers[kept] = {
			name  = name,
			value = value,
		}
		kept += 1
	}

	out.trailers = trailers[:kept]

	if stream_present(response.stream) {
		stream := response.stream
		response.stream = {}
		prepared := response^
		prepared.stream = stream
		if !queue_stream_response(task, prepared) {
			return .Failed
		}
		out.stream = {
			data = state,
			next = http3_stream_next,
			drop = http3_stream_drop,
		}

		// The stream owner already started its total lifetime and applied inherited
		// cancellation. Forward the remaining monotonic budget, never restart it.
		out.response_timeout = max(time.Nanosecond, time.tick_diff(time.tick_now(), task.streaming.expires))
	} else if response_body_allowed(response.status, task.request.method) {
		out.body = response.body
	}

	return .Ready
}

// The HTTP/3 response field section carries at most 63 fields besides :status.
HTTP3_RESPONSE_FIELDS :: 63

http3_skip_response_header :: proc(lower: string) -> bool {
	return lower == "content-length" || http.response_header_forbidden_h2_h3(lower)
}

// A field the HTTP/3 wire layer will accept: a lowercase token name, and a
// value with no control byte but HTAB and no SP or HTAB at either end.
http3_field_valid :: proc(lower, value: string) -> bool {
	if !http.header_name_valid(lower) || !http.header_value_valid(value) || http.header_value_trim(value) != value {
		return false
	}

	for c in lower {
		if c >= 'A' && c <= 'Z' {
			return false
		}
	}

	return true
}

http3_stream_next :: proc(data: rawptr, dst: []u8) -> (int, http3.Stream_Status) {
	state := cast(^Http3_Request)data
	if len(dst) == 0 {
		return 0, .Pending
	}
	task := &state.connection
	context.logger = task.runtime.logger
	context.temp_allocator = mem.dynamic_arena_allocator(&task.arena)
	stream := task.streaming
	if stream == nil || state.failed {
		return 0, .Failed
	}

	// Its timer wakes the listener: no further turn is asked for.
	if !stream.pending && !stream.terminal && stream_still_waiting(task) {
		return 0, .Pending
	}

	if !stream.pending && !stream.terminal {
		result := produce_stream(task)

		if result == .Done {
			state.failed = true
			return 0, .Failed
		}

		if !stream.pending && !stream.terminal {
			// A producer that yields armed no timer: it asks for another turn.
			if result == .Yield {
				state.owner._again = true
			}
			return 0, .Pending
		}
	}

	if stream.terminal {
		task.response_finished = true
		return 0, .Done
	}

	body, ok := async.exchange_body(&stream.exchange)
	if !ok {
		return 0, .Failed
	}
	n := copy(dst, body[state.offset:])
	state.offset += n

	if state.offset == len(body) {
		state.offset = 0
		// Destroy the accepted chunk before the next producer callback. The wire
		// owns its bounded copy and never borrows producer storage across calls.
		stream.pending = false
		context.allocator = request_default_allocator(task)
		if !async.exchange_release_body(&stream.exchange) {
			return 0, .Failed
		}
	}

	return n, .Chunk
}
http3_stream_drop :: proc(data: rawptr) {
	state := cast(^Http3_Request)data
	drop_response_stream(&state.connection)
}
http3_release :: proc(user: rawptr, wire: ^http3.Server_Request) {
	state := cast(^Http3_Request)wire.user_data
	wire.user_data = nil
	if state == nil {
		return
	}
	task := &state.connection
	task.response_finished = wire.completed
	discard_request_response(task, &state.response)
	drop_deferred(task)
	drop_response_stream(task)
	finish_request_context(task)
	release_task_storage(task)
	sync.atomic_sub(&task.runtime.active_connections, 1)
	drain_connection_finished(task.runtime)
	free(state, rt.heap_allocator())
}

http3_allow_early :: proc(data: rawptr, wire: ^http3.Server_Request) -> bool {
	owner := cast(^Http3)data

	if owner.config.early_request_policy == nil {
		return false
	}

	state := cast(^Http3_Request)wire.user_data

	if state == nil {
		state = http3_create_request(owner, wire)

		if state == nil {
			return false
		}

		wire.user_data = state
	}

	// A request whose header view could not be built must not reach the policy.
	if state.failed {
		return false
	}

	return owner.config.early_request_policy(owner.config.early_request_data, &state.connection.request)
}

// Opt into Server.timeouts for native per-stream phases. CONNECT acceptance
// and closing are explicit; accepted tunnels have no request lifetime cap.
Http3_Phase_Config :: struct {
	enabled:                       bool,
	connect_accept, connect_close: time.Duration,
}

http3_phases_valid :: proc(config: Http3_Phase_Config) -> bool {
	if !config.enabled {
		return true
	}

	return(
		config.connect_accept > 0 &&
		config.connect_accept <= MAX_SERVER_TIMEOUT &&
		config.connect_close > 0 &&
		config.connect_close <= MAX_SERVER_TIMEOUT \
	)
}

http3_phase_policy :: proc(config: Http3_Phase_Config, timeouts: Resolved_Timeouts) -> http3.Request_Phase_Policy {
	if !config.enabled {
		return {}
	}

	return {
		enabled = true,
		header = timeouts.header,
		body = timeouts.body,
		large_body = timeouts.large_body,
		large_body_threshold = REQUEST_BODY_LIMIT,
		response = timeouts.response,
		connect_accept = config.connect_accept,
		connect_close = config.connect_close,
	}
}

Http3_Upgrade_IO :: struct {
	state:    ^Http3_Request,
	endpoint: ^http3.Connect_Stream,
	// The handler took input or queued output during this resume.
	moved:    bool,
}
http3_upgrade_response :: proc(
	owner: ^Http3,
	wire: ^http3.Server_Request,
	state: ^Http3_Request,
	out: ^http3.Server_Response,
) -> (
	bool,
	http3.Response_Status,
) {
	response := &state.response
	if response.upgrade.resume == nil && response.upgrade.drop == nil && response.upgrade.data == nil {
		return false, .Pending
	}
	if wire.connect == nil || wire.protocol != "websocket" || response.upgrade.resume == nil {
		return false, .Pending
	}
	// An unset status means 200, as it does for every other response.
	if response.status == .None {
		response.status = .OK
	}
	if response.status != .OK || stream_present(response.stream) || len(response.body) > 0 {
		discard_request_response(&state.connection, response)
		out.status = .Internal_Server_Error
		return true, .Ready
	}
	task := &state.connection
	if !resource_copy_response(task, response) {
		return true, .Failed
	}
	fields, error := make([]http3.Field, len(response.headers) + 1, task.request.allocator)

	if error != nil {
		return true, .Failed
	}
	count := 0
	for header in response.headers {
		name, e := strings.to_lower(header.name, task.request.allocator)

		if e != nil {
			return true, .Failed
		}

		if http3_skip_response_header(name) {
			continue
		}

		value := http.header_value_trim(header.value)
		if !http3_field_valid(name, value) || count == HTTP3_RESPONSE_FIELDS {
			discard_request_response(&state.connection, response)
			out.status = .Internal_Server_Error
			return true, .Ready
		}

		fields[count] = {
			name  = name,
			value = value,
		}
		count += 1
	}
	dated := false
	for i in 0 ..< count {
		if fields[i].name == "date" {
			dated = true
			break
		}
	}
	if !dated && count < HTTP3_RESPONSE_FIELDS {
		storage, date_error := make([]u8, http.DATE_LENGTH, task.request.allocator)
		if date_error != nil {
			return true, .Failed
		}
		fields[count] = {
			name  = "date",
			value = http.date_format(storage, time.now()),
		}
		count += 1
	}
	task.upgrade = response.upgrade
	response.upgrade = {}
	out.status = .OK
	out.headers = fields[:count]
	out.duplex = {
		data   = state,
		resume = http3_upgrade_resume,
		drop   = http3_upgrade_drop,
	}
	return true, .Ready
}
http3_upgrade_resume :: proc(data: rawptr, endpoint: ^http3.Connect_Stream) -> http3.Duplex_Status {
	state := cast(^Http3_Request)data
	task := &state.connection

	if endpoint.cancelled {
		cancel_request_context(task.request.cancellation, .Peer_Closed)
	}

	if task.upgrade.resume == nil {
		return .Done
	}

	transport := Http3_Upgrade_IO {
		state    = state,
		endpoint = endpoint,
	}
	io := Upgrade_IO {
		runtime      = &state.owner.runtime.executor,
		connection   = &task.connection,
		stream_data  = &transport,
		stream_read  = http3_upgrade_read,
		stream_write = http3_upgrade_write,
		stream_wait  = http3_upgrade_wait,
	}

	result := resume_upgrade(task, &io)

	// The listener moves a tunnel's bytes once a step, around this call: one
	// buffer in before it and one out after it. A handler that took input,
	// queued output or asked to run again may have more to do than that step
	// had room for, and no datagram announces it: the listener steps again.
	// A step that moves nothing for the handler ends the chain.
	if result == .Yield || transport.moved {
		state.owner._again = true
	}

	return .Done if result == .Done else .Pending
}
http3_upgrade_drop :: proc(data: rawptr) {
	drop_upgrade(&(cast(^Http3_Request)data).connection)
}
http3_upgrade_expired :: proc(io: ^Http3_Upgrade_IO, deadline: async.Deadline) -> bool {
	return deadline.epoch != 0 && async.deadline_after(&io.state.owner.runtime.executor, 0).at >= deadline.at
}
http3_upgrade_error :: proc(status: http3.Connect_IO_Status) -> async.Error {
	switch status {
	case .None:
		return nil
	case .Pending:
		return .Pending
	case .End:
		return .EOF
	case .Cancelled:
		return .Host_Cancelled
	case .Failed:
		return .Handle_Closed
	}

	return .Handle_Closed
}
http3_upgrade_read :: proc(data: rawptr, dst: []u8, deadline: async.Deadline) -> (int, async.Error) {
	io := cast(^Http3_Upgrade_IO)data

	if http3_upgrade_expired(io, deadline) {
		return 0, .Deadline_Exceeded
	}

	n, status := http3.connect_read(io.endpoint, dst)
	io.moved ||= n > 0

	return n, http3_upgrade_error(status)
}
http3_upgrade_write :: proc(data: rawptr, src: []u8, deadline: async.Deadline) -> (int, async.Error) {
	io := cast(^Http3_Upgrade_IO)data

	if http3_upgrade_expired(io, deadline) {
		return 0, .Deadline_Exceeded
	}

	n, status := http3.connect_write(io.endpoint, src)
	io.moved ||= n > 0

	return n, http3_upgrade_error(status)
}
http3_upgrade_wait :: proc(data: rawptr, read, write: bool, deadline: async.Deadline) -> async.Error {
	io := cast(^Http3_Upgrade_IO)data

	if io.endpoint.cancelled {
		return .Host_Cancelled
	}

	if http3_upgrade_expired(io, deadline) {
		return .Deadline_Exceeded
	}

	if read && (io.endpoint.input_n > 0 || io.endpoint.remote_fin) {
		return {}
	}

	if write && io.endpoint.output_n < len(io.endpoint.output) - 4 {
		return {}
	}

	if deadline.epoch != 0 {
		return async.error_from_runtime(async.sleep_until_earlier(&io.state.owner.runtime.executor, deadline))
	}

	return .Pending
}

// The listener's coding lane. Retired with the process: offload_join is refused
// on a runtime worker, and the listener task is one.
@(private = "file")
http3_coding_once: sync.Once
@(private = "file")
http3_coding_pool: async.Offload_Pool
@(private = "file")
http3_coding_pool_ready: bool

@(private = "file")
http3_coding_pool_start :: proc() {
	http3_coding_pool_ready = async.offload_init(&http3_coding_pool, {workers = 1, capacity = 16}) == nil
}

// For tests: a submit refused as if the queue were full.
@(private)
http3_coding_refuse_for_test: bool
// For tests: runs on the coding worker before each job, to hold it there.
@(private)
http3_coding_hold_for_test: proc()

@(private = "file")
http3_coding_run :: proc(data: rawptr, ctx: async.Offload_Work_Context) -> bool {
	if http3_coding_hold_for_test != nil {
		http3_coding_hold_for_test()
	}
	return content_coding_worker_run(data, ctx)
}

// Coding runs on the offload pool, never on this listener. The worker calls
// content_coding_prepare; the owner installs the result and charges the plain body.
@(private = "file")
http3_coding_wanted :: proc(task: ^Connection_Task, response: ^Response) -> bool {
	if !http3_coding_pool_ready || response == nil || response.uncoded || task.request.allocator.procedure == nil {
		return false
	}

	streaming := stream_present(response.stream)
	if streaming && len(response.body) != 0 {
		return false
	}

	plain := len(response.body)
	if streaming {
		if response.stream.content_length < 0 || response.stream.content_length > i64(GZIP_MAX_INPUT) {
			return false
		}
		plain = int(response.stream.content_length)
	}

	if !coding_eligible(response^, plain) || !header_room(response.headers) {
		return false
	}

	choice := parse_accept_encoding(task.request.headers)
	return choice.present && choice.valid
}

// Keeps a finished response, or submits coding and leaves the request pending.
// false refuses the response. A coding job already in flight is installed as-is.
@(private = "file")
http3_coding_follow :: proc(owner: ^Http3, state: ^Http3_Request, response: ^Response) -> bool {
	if state.coding || !http3_coding_wanted(&state.connection, response) {
		state.response = response^
		state.ready = true
		return true
	}

	return http3_coding_begin(owner, state, response)
}

// The owner keeps the handler's stream and upgrade here: the job holds no
// application callback, so whatever thread disposes of it runs none.
@(private = "file")
Http3_Coding_State :: struct {
	handle:  async.Offload_Handle,
	work:    async.Offload_Work,
	stream:  Response_Stream,
	upgrade: Upgrade,
	// The server's count of submitted jobs; see Server_Runtime.http3_coding_jobs.
	jobs:    ^int,
	started: bool,
}

@(private = "file")
Http3_Coding_Notice :: struct {
	signal: async.Signal,
}

@(private = "file")
http3_coding_wake :: proc(data: rawptr) {
	_ = async.signal_wake((cast(^Http3_Coding_Notice)data).signal)
}

@(private = "file")
http3_coding_drop_notice :: proc(data: rawptr) {
	notice := cast(^Http3_Coding_Notice)data
	async.signal_release(&notice.signal)
	free(notice, rt.heap_allocator())
}

@(private = "file")
http3_coding_drop_prepared :: proc(data: rawptr) {
	prepared := cast(^Content_Coding_Prepared)data
	if prepared == nil {
		return
	}

	// A stream the worker wrapped is freed here; its inner drop is nil, so no
	// application code runs on this thread.
	if !prepared.transferred && prepared.response.stream.drop != nil {
		prepared.response.stream.drop(prepared.response.stream.data)
	}

	outstanding := prepared.outstanding
	mem.dynamic_arena_destroy(&prepared.arena)
	free(prepared, rt.heap_allocator())
	// Last: once it reaches zero, serve may free the runtime the limit lives in.
	if outstanding != nil {
		sync.atomic_sub(outstanding, 1)
	}
}

@(private = "file")
http3_coding_drop :: proc(data: rawptr) {
	state := cast(^Http3_Coding_State)data
	if state == nil {
		return
	}

	if state.started {
		_ = async.offload_cancel(state.handle)
		_ = async.offload_release(&state.handle)
	} else if state.work.drop != nil {
		state.work.drop(state.work.data)
	}

	// Under drop_deferred: the request's allocator is set and its heap is live.
	if state.stream.drop != nil {
		state.stream.drop(state.stream.data)
	}
	if state.upgrade.drop != nil {
		state.upgrade.drop(state.upgrade.data)
	}

	free(state, rt.heap_allocator())
}

@(private = "file")
http3_coding_prepare_job :: proc(
	task: ^Connection_Task,
	response: ^Response,
	state: ^Http3_Coding_State,
) -> (
	^Content_Coding_Prepared,
	bool,
) {
	prepared, alloc_error := new(Content_Coding_Prepared, rt.heap_allocator())
	if alloc_error != nil || prepared == nil {
		return nil, false
	}

	heap := rt.heap_allocator()
	mem.dynamic_arena_init(
		&prepared.arena,
		block_allocator = heap,
		array_allocator = heap,
		block_size = 16 * mem.Kilobyte,
		out_band_size = 8 * mem.Kilobyte,
	)
	allocator := mem.dynamic_arena_allocator(&prepared.arena)
	request_headers, request_ok := clone_headers(task.request.headers, allocator)
	response_headers, response_ok := clone_headers(response.headers, allocator)
	trailers, trailers_ok := clone_headers(response.trailers, allocator)
	body: []u8
	body_ok := true
	if len(response.body) > 0 {
		cloned, body_error := make([]u8, len(response.body), allocator)
		if body_error != nil {
			body_ok = false
		} else {
			copy(cloned, response.body)
			body = cloned
		}
	}

	if !request_ok || !response_ok || !trailers_ok || !body_ok {
		mem.dynamic_arena_destroy(&prepared.arena)
		free(prepared, heap)
		return nil, false
	}

	prepared.original = response.body
	prepared.source = body
	prepared.limit = runtime_coding_limit(task.runtime)
	prepared.request = {
		allocator          = allocator,
		backing_allocator  = heap,
		method             = task.request.method,
		headers            = request_headers,
	}
	prepared.response = response^
	prepared.response.headers = response_headers
	prepared.response.trailers = trailers
	prepared.response.body = body
	prepared.response.deferred = {}
	// The worker may wrap the stream but never drops it: the owner keeps the
	// callbacks in state and takes them back when the job ends, whatever way.
	prepared.response.stream.drop = nil
	prepared.response.upgrade = {}
	state.stream = response.stream
	state.upgrade = response.upgrade
	response.stream = {}
	response.upgrade = {}
	response.deferred = {}
	return prepared, true
}

@(private = "file")
http3_coding_begin :: proc(owner: ^Http3, state: ^Http3_Request, response: ^Response) -> bool {
	task := &state.connection
	coding, alloc_error := new(Http3_Coding_State, rt.heap_allocator())
	if alloc_error != nil || coding == nil {
		discard_request_response(task, response)
		return false
	}

	prepared, ok := http3_coding_prepare_job(task, response, coding)
	if !ok {
		free(coding, rt.heap_allocator())
		discard_request_response(task, response)
		return false
	}

	if task.runtime != nil {
		coding.jobs = &task.runtime.http3_coding_jobs
	}
	coding.work = {
		data = prepared,
		run  = http3_coding_run,
		drop = http3_coding_drop_prepared,
	}
	wrapper := Response {
		deferred = {
			data = coding,
			poll = http3_coding_poll,
			drop = http3_coding_drop,
		},
	}
	state.coding_plain = prepared.original
	state.coding = true
	if !start_deferred(task, wrapper, &owner.task) {
		return false
	}

	return true
}

@(private = "file")
http3_coding_submit :: proc(state: ^Http3_Coding_State, io: ^Deferred_IO) -> async.Error {
	if http3_coding_refuse_for_test {
		return async.General_Error.Capacity
	}

	notice, alloc_error := new(Http3_Coding_Notice, rt.heap_allocator())
	if alloc_error != nil {
		return alloc_error
	}

	retained, retain_error := async.signal_retain(io.wake)
	if retain_error != nil {
		free(notice, rt.heap_allocator())
		return retain_error
	}

	notice.signal = retained
	notification := async.Offload_Notification {
		data = notice,
		wake = http3_coding_wake,
		drop = http3_coding_drop_notice,
	}
	// Counted before the pool can dispose of it, uncounted if it is refused.
	prepared := cast(^Content_Coding_Prepared)state.work.data
	if state.jobs != nil {
		prepared.outstanding = state.jobs
		sync.atomic_add(state.jobs, 1)
	}
	// Unmanaged: the worker must not reserve on the request budget. The owner
	// charges the plain body after the encoded bytes are installed.
	handle, admission := async.offload_submit_scoped(
		&http3_coding_pool,
		&state.work,
		&notification,
		request_deadline(io.cancellation),
		{},
		0,
	)
	if admission != nil {
		if prepared.outstanding != nil {
			sync.atomic_sub(prepared.outstanding, 1)
			prepared.outstanding = nil
		}
		http3_coding_drop_notice(notice)
		return admission
	}

	state.handle = handle
	state.started = true
	return nil
}

@(private = "file")
http3_coding_install :: proc(
	state: ^Http3_Coding_State,
	prepared: ^Content_Coding_Prepared,
	allocator: mem.Allocator,
) -> (
	Response,
	bool,
) {
	headers, headers_ok := clone_headers(prepared.response.headers, allocator)
	trailers, trailers_ok := clone_headers(prepared.response.trailers, allocator)
	if !headers_ok || !trailers_ok {
		return {}, false
	}

	result := prepared.response
	result.headers = headers
	result.trailers = trailers
	result.deferred = {}
	encoded := prepared.response.body
	if raw_data(encoded) != raw_data(prepared.source) {
		storage, err := make([]u8, len(encoded), allocator)
		if err != nil {
			return {}, false
		}
		copy(storage, encoded)
		result.body = storage
	} else {
		result.body = prepared.original
	}

	// The handler's callbacks go back to the response. A stream the worker
	// wrapped gets its inner drop back; one it left as is keeps what the worker
	// set (HEAD's length) and gets its drop back.
	if result.stream.next == coding_next {
		(cast(^Coding_Stream)result.stream.data).inner = state.stream
	} else {
		result.stream.drop = state.stream.drop
	}
	result.upgrade = state.upgrade
	state.stream = {}
	state.upgrade = {}
	prepared.response.stream = {}
	prepared.response.upgrade = {}
	prepared.transferred = true
	return result, true
}

// A job the pool refused: the response goes out as the handler made it, with
// the Vary content_coding_prepare adds when its encoder limit refuses one. The
// job was never submitted, so http3_coding_drop frees it.
@(private = "file")
http3_coding_plain :: proc(state: ^Http3_Coding_State, io: ^Deferred_IO) -> (Response, Deferred_Step) {
	prepared := cast(^Content_Coding_Prepared)state.work.data
	if prepared == nil {
		return {}, .Failed
	}

	headers, headers_ok := clone_headers(prepared.response.headers, io.allocator)
	trailers, trailers_ok := clone_headers(prepared.response.trailers, io.allocator)
	if !headers_ok || !trailers_ok {
		return {}, .Failed
	}

	if !vary_lists_encoding(headers) {
		varied, error := make([]Header, len(headers) + 1, io.allocator)
		if error != nil {
			return {}, .Failed
		}
		copy(varied, headers)
		varied[len(headers)] = {"Vary", "Accept-Encoding"}
		headers = varied
	}

	result := prepared.response
	result.headers = headers
	result.trailers = trailers
	result.body = prepared.original
	result.stream = state.stream
	result.upgrade = state.upgrade
	result.deferred = {}
	state.stream = {}
	state.upgrade = {}
	return result, .Ready
}

@(private = "file")
http3_coding_poll :: proc(data: rawptr, io: ^Deferred_IO) -> (Response, Deferred_Step) {
	state := cast(^Http3_Coding_State)data
	if !state.started {
		error := http3_coding_submit(state, io)
		if error != nil {
			if async.is_timeout(error) {
				return {status = .Gateway_Timeout, close_connection = true}, .Ready
			}
			return http3_coding_plain(state, io)
		}
	}

	view, poll_error := async.offload_poll(state.handle)
	if poll_error != nil {
		return {}, .Failed
	}

	switch view.outcome {
	case .Pending:
		return {}, .Waiting
	case .Succeeded:
		prepared := cast(^Content_Coding_Prepared)view.data
		if prepared == nil {
			return {}, .Failed
		}
		response, ok := http3_coding_install(state, prepared, io.allocator)
		if !ok {
			discard_response(&response)
			return {}, .Failed
		}
		return response, .Ready
	case .Expired:
		return {status = .Gateway_Timeout, close_connection = true}, .Ready
	case .Cancelled:
		return {status = .Service_Unavailable, close_connection = true}, .Ready
	case .Failed:
		return {status = .Internal_Server_Error}, .Ready
	}

	return {}, .Failed
}
