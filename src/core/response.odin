package saba_core

import http "shared:async/http"
import http1 "shared:async/http/v1"
import "core:log"
import "core:time"
import rt "base:runtime"
import "core:mem"
import "core:strconv"
import "core:strings"
import async "shared:async"

RESPONSE_HEADER_LIMIT :: 8192

// A response trailer field a handler may not send. The shared lists cover the
// fields RFC 9110 section 6.5.1 keeps out of trailers and the connection-specific
// fields HTTP/2 and HTTP/3 never send, including a pseudo-header. Both protocols
// skip these fields and send the rest. An illegal name or value, or more than
// H2_FIELD_CAP kept fields, drops the whole trailer section on either protocol.
trailer_field_forbidden :: proc(lower: string) -> bool {
	return http.trailer_field_forbidden(lower) || http.response_header_forbidden_h2_h3(lower)
}

// Header values and body must survive until the server finishes sending.
// Use request.allocator for dynamic response data.
Response :: struct {
	// status, headers, trailers and body, as async's shared type: a handler
	// that has an async.HTTP_Response returns {http = it}.
	using http:       async.HTTP_Response,
	// Force close even when bounded keep-alive is enabled.
	close_connection: bool,
	// Owned optional HTTP/1 upgrade continuation, transferred on handler return.
	upgrade:          Upgrade,
	stream:           Response_Stream,
	deferred:         Deferred_Response,
	// The body is already the final representation (a prepared, possibly
	// precompressed one): content coding is not applied after the handler.
	uncoded:          bool,
}

response_body_allowed :: proc(status: HTTP_Status, method: HTTP_Method) -> bool {
	return method != .HEAD && http.response_body_allowed(status)
}

// Copies the header list out of the caller's stack into the request arena.
// Header strings and body remain borrowed: use literals or request allocations.
make_response :: proc(
	request: ^Request,
	status: HTTP_Status = .OK,
	headers: []Header = nil,
	body: []u8 = nil,
) -> Response {
	if len(headers) == 0 {
		return Response{status = status, body = body}
	}

	stored_headers, err := make([]Header, len(headers), request.allocator)
	if err != nil {
		log.error("Could not allocate response headers:", err)

		return Response{status = .Internal_Server_Error}
	}

	copy(stored_headers, headers)

	return Response{status = status, headers = stored_headers, body = body}
}

response_headers :: proc(response: Response, buffer: []u8, keep_alive: bool = false) -> (data: []u8, ok: bool) {
	if len(response.trailers) > 0 {
		return nil, false
	}

	if stream_present(response.stream) || deferred_present(response.deferred) {
		return nil, false
	}
	status := response.status
	if status == .None {
		status = .OK
	}

	text := status_text(status)

	if text == "" {
		log.error("Invalid HTTP response status:", i32(status))

		return
	}

	body_forbidden := !http.response_body_allowed(status)

	if body_forbidden && len(response.body) != 0 {
		log.error("HTTP response status does not allow a body:", status)

		return
	}

	profile: http1.Response_Profile = .Close

	if status == .Switching_Protocols {
		profile = .Upgrade
	} else if keep_alive {
		profile = .Keep_Alive
	}

	// The server writes the framing fields itself. The encoder accepts a
	// handler's own Content-Length only when it states the body's real length,
	// and writes Date on a final response that does not carry one.
	fields := response.headers
	date_text: [http.DATE_LENGTH]u8
	date_value := http.date_format(date_text[:], time.now())

	written, error := http1.response_head_encode_profile(
		buffer,
		{status = status, headers = fields, content_length = i64(len(response.body))},
		profile,
		max_bytes = RESPONSE_HEADER_LIMIT,
		date = date_value,
	)

	if error != nil {
		if name, reason := response_header_fault(fields, profile, i64(len(response.body))); name != "" {
			log.errorf("Invalid HTTP response header %q: %s", name, reason)
		} else {
			log.error("Invalid HTTP response headers:", error)
		}
		return
	}

	return buffer[:written], true
}

// Names the first field the head encoder refuses, for the log line a handler
// author needs. Empty when the fault is not one field (for example total size).
response_header_fault :: proc(
	fields: []Header,
	profile: http1.Response_Profile,
	content_length: i64,
) -> (
	name, reason: string,
) {
	index, fault := http1.response_fields_fault(fields, profile, content_length)
	if index < 0 {
		return "", ""
	}
	name = fields[index].name

	switch fault {
	case .None:
		return "", ""
	case .Invalid_Name:
		reason = "the name is not a valid token"
	case .Invalid_Value:
		reason = "the value contains a control character"
	case .Reserved:
		reason = "the server sets this field; handlers must not"
	case .Content_Length_Mismatch:
		reason = "a Content-Length must equal the body length, and a streamed body of unknown length has none"
	case .Upgrade_Outside_101:
		reason = "only a 101 response may carry it"
	case .Upgrade_Empty:
		reason = "the value is empty"
	}

	return
}

// Deprecated blocking send; see write_connection. A handler should return its
// Response instead, which is written without holding a worker.
send_response :: proc(conn: ^Connection, response: Response, request_method: HTTP_Method = .GET) -> bool {
	prepared := response

	if stream_present(prepared.stream) || deferred_present(prepared.deferred) {
		discard_response(&prepared)
		return false
	}

	buffer: [RESPONSE_HEADER_LIMIT]u8
	headers, ok := response_headers(prepared, buffer[:])
	if !ok {
		return false
	}

	duration := conn._timeouts.response
	if duration == 0 {
		duration = RESPONSE_SEND_TIMEOUT
	}
	conn.write_deadline = time.tick_add(time.tick_now(), duration)

	if !send_bytes(conn, headers, "HTTP response headers") {
		return false
	}

	if request_method == .HEAD {
		return true
	}

	return send_bytes(conn, prepared.body, "HTTP response body")
}

// Disposes transferred continuations when a late response cannot be queued.
// Body/header borrows remain owned by their request arena.
discard_response :: proc(response: ^Response) {
	if response == nil {
		return
	}
	old := response^
	response^ = {}
	if old.deferred.drop != nil {
		old.deferred.drop(old.deferred.data)
	}
	if old.upgrade.drop != nil {
		old.upgrade.drop(old.upgrade.data)
	}
	if old.stream.drop != nil {
		old.stream.drop(old.stream.data)
	}
}

Stream_Step :: enum {
	Chunk,
	Waiting,
	Yield,
	Done,
	Failed,
}

// Returning a stream transfers producer ownership even if head validation/send
// fails. next/drop run serially outside locks and may migrate workers. Producers
// should do bounded, nonblocking work; the opt-in file adapter documents its
// synchronous filesystem latency. Producer data must survive through drop. An accepted
// chunk is released before the next producer call, and before producer drop.
Response_Stream :: struct {
	data:            rawptr,
	next:            proc(data: rawptr, io: ^Stream_IO) -> Stream_Step,
	drop:            proc(data: rawptr),
	// -1 selects chunked transfer; zero is a known empty representation.
	content_length:  i64,
	// Zero selects 64 KiB retained backing and 8 MiB total produced bytes.
	max_chunk_bytes: int,
	max_body_bytes:  i64,
	// Total stream lifetime. Zero inherits the response timeout as a stall
	// budget on HTTP/1: bytes the peer accepts re-arms it while the stream keeps
	// the minimum average rate (see Timeout_Config).
	timeout:         time.Duration,
}

// All fields/views are borrowed only until next returns. Use stream_wait for
// timer suspension; raw runtime/task pointers must not escape into host jobs.
Stream_IO :: struct {
	resources:            async.Budget_Scope,
	backing_allocator:    mem.Allocator,
	runtime:              ^async.Runtime,
	cancellation:         Request_Context,
	max_chunk_bytes:      int,
	_exchange:            ^async.Exchange_Body,
	_deadline:            async.Deadline,
	// What stream_wait armed, once it did.
	_wait:                async.Deadline,
	_submitted, _waiting: bool,
}

Stream_Backing :: async.Exchange_Backing

// The one entry point for handing a chunk to the response stream; a zero
// Backing keeps the caller's chunk storage semantics.
stream_submit :: proc(io: ^Stream_IO, chunk: ^async.Owned_Chunk, backing: Stream_Backing = {}) -> async.Exchange_Submit_Result {
	if io == nil || io._exchange == nil || chunk == nil || len(chunk.data) == 0 {
		return .Invalid
	}
	if io._submitted || io._waiting {
		return .Backpressure
	}
	result := async.exchange_submit_backing(io._exchange, chunk, backing)
	if result == .Accepted {
		io._submitted = true
	}
	return result
}

stream_wait :: proc(io: ^Stream_IO, deadline: async.Deadline) -> async.Error {
	if io == nil || io.runtime == nil || io._submitted || io._waiting || deadline.epoch != io._deadline.epoch {
		return async.General_Error.Invalid_Config
	}
	bounded := deadline
	bounded.at = min(bounded.at, io._deadline.at)
	// One task serves every stream of an HTTP/2 or HTTP/3 connection, so a
	// producer must not replace the earlier timer another one armed this turn.
	error := async.sleep_until_earlier(io.runtime, bounded)
	if error == .Pending {
		io._waiting = true
		io._wait = bounded
	}

	return async.error_from_runtime(error)
}

stream_present :: proc(producer: Response_Stream) -> bool {
	return(
		producer.next != nil ||
		producer.drop != nil ||
		producer.data != nil ||
		producer.content_length != 0 ||
		producer.max_chunk_bytes != 0 ||
		producer.max_body_bytes != 0 ||
		producer.timeout != 0 \
	)
}

Response_Stream_State :: struct {
	allocator:                  mem.Allocator,
	producer:                   Response_Stream,
	exchange:                   async.Exchange_Body,
	expires:                    time.Tick,
	deadline:                   async.Deadline,
	// Set when the stream inherited the response timeout: write progress moves
	// `expires` forward by `stall`, never past what `sent` bytes earn since
	// `started`, nor past the request deadline in `limit`.
	stall:                      time.Duration,
	started, limit:             time.Tick,
	sent:                       i64,
	prefix:                     [32]u8,
	chunked, pending, terminal: bool,
	max_chunk_bytes:            int,
	// Until when the producer waits, after it returned .Waiting; zero otherwise.
	wait:                       async.Deadline,
}

drop_response_stream :: proc(task: ^Connection_Task) {
	old := task.streaming
	task.streaming = nil
	if old == nil {
		return
	}
	async.exchange_destroy(&old.exchange)
	producer := old.producer
	old.producer = {}
	if producer.drop != nil {
		context.allocator = request_default_allocator(task)
		producer.drop(producer.data)
	}
	free(old, old.allocator)
}

stream_write_budget :: proc(task: ^Connection_Task) -> bool {
	state := task.streaming
	remaining := time.tick_diff(time.tick_now(), state.expires)

	if remaining <= 0 {
		observe_failure(task, .Timeout)
		cancel_request_context(task.request.cancellation, .Deadline)
		return false
	}

	arm_write_deadline(task, min(remaining, task.runtime.timeouts.response))
	task.output_index = 0
	task.output_offset = 0
	task.phase = .Write

	return true
}

queue_stream_response :: proc(task: ^Connection_Task, response: Response) -> bool {
	producer := response.stream
	if producer.next == nil ||
	   len(response.body) != 0 ||
	   task.upgrade.data != nil ||
	   task.upgrade.resume != nil ||
	   task.upgrade.drop != nil {
		if producer.drop != nil {
			context.allocator = request_default_allocator(task)
			producer.drop(producer.data)
		}
		observe_failure(task, .Protocol_Error)
		return false
	}

	allocator := task.request.backing_allocator
	if allocator.procedure == nil {
		allocator = rt.heap_allocator()
	}
	state, error := new(Response_Stream_State, allocator)

	if error != nil || state == nil {
		if producer.drop != nil {
			context.allocator = request_default_allocator(task)
			producer.drop(producer.data)
		}
		if resource_pressure(task) {
			return resource_reject(task)
		}
		observe_failure(task, .Allocation_Error)
		return false
	}

	state.producer, state.allocator = producer, allocator
	task.streaming = state
	limit := producer.max_chunk_bytes
	if limit == 0 {
		limit = 64 * mem.Kilobyte
	}
	duration := producer.timeout
	inherits := duration == 0
	if inherits {
		duration = task.runtime.timeouts.response
	}

	if limit < 1 || limit > mem.Megabyte || duration <= 0 || duration > MAX_SERVER_TIMEOUT {
		observe_failure(task, .Protocol_Error)
		return false
	}

	state.max_chunk_bytes = limit
	state.expires = time.tick_add(time.tick_now(), duration)
	inherited := request_deadline(task.request.cancellation)

	if inherits {
		state.stall = duration
		state.started = time.tick_now()
		state.limit = inherited
	}

	if inherited != (time.Tick{}) && time.tick_diff(inherited, state.expires) > 0 {
		state.expires = inherited
	}
	remaining := time.tick_diff(time.tick_now(), state.expires)

	if remaining <= 0 {
		observe_failure(task, .Timeout)
		return false
	}

	state.deadline = async.deadline_after(&task.runtime.executor, remaining)
	method: http.Method = .GET
	if task.request.method == .HEAD {
		method = .HEAD
	}
	if initialized := async.exchange_init(
		&state.exchange,
		method,
		{
			chunk_capacity = 1,
			max_retained_bytes = limit,
			max_response_body_bytes = producer.max_body_bytes,
			scope = task.resource_operation,
		},
		allocator,
	); initialized != nil {
		_, rejected := initialized.(async.Budget_Scope_Error)
		if rejected || resource_pressure(task) {
			drop_response_stream(task)
			return resource_reject(task)
		}

		observe_failure(task, .Protocol_Error)
		return false
	}

	status := response.status
	if status == .None {
		status = .OK
	}
	head := http.Response_Head {
		status         = status,
		headers        = response.headers,
		content_length = producer.content_length,
	}

	// HTTP/2 and HTTP/3 frame the body themselves: the fields their buffered
	// responses drop are dropped here too, and no HTTP/1 head is encoded.
	multiplexed := task.request.version == "HTTP/2" || task.request.version == "HTTP/3"
	if multiplexed {
		arena := mem.dynamic_arena_allocator(&task.arena)
		fields, fe := make([]Header, len(response.headers), arena)
		kept := 0

		for header in response.headers {
			if fe != nil {
				break
			}
			lower: string
			lower, fe = strings.to_lower(header.name, arena)
			if fe != nil {
				break
			}
			if lower == "content-length" || http.response_header_forbidden_h2_h3(lower) {
				continue
			}
			fields[kept] = header
			kept += 1
		}

		if fe != nil {
			if resource_pressure(task) {
				drop_response_stream(task)
				return resource_reject(task)
			}

			observe_failure(task, .Allocation_Error)
			return false
		}

		head.headers = fields[:kept]
	}

	if async.exchange_respond(&state.exchange, head) != nil {
		if resource_pressure(task) {
			drop_response_stream(task)
			return resource_reject(task)
		}

		stream_head_fault(task, head.headers, content_length = producer.content_length)
		return false
	}

	// An HTTP/1.0 peer cannot read chunked framing: a body of unknown length is
	// delimited by closing the connection, which request_wants_close ensures.
	legacy := task.request.version == HTTP_VERSION_1_0 && producer.content_length < 0
	n := 0
	buffer: []u8

	if !multiplexed {
		stored, _ := async.exchange_head(&state.exchange)
		ae: mem.Allocator_Error
		buffer, ae = make([]u8, RESPONSE_HEADER_LIMIT, mem.dynamic_arena_allocator(&task.arena))

		if ae != nil {
			if resource_pressure(task) {
				drop_response_stream(task)
				return resource_reject(task)
			}

			observe_failure(task, .Allocation_Error)
			return false
		}

		task.reuse_after_write = !response.close_connection && response_can_reuse(task, status)
		profile: http1.Response_Profile = .Close
		if task.reuse_after_write {
			profile = .Keep_Alive
		}
		e: http.Error
		date_text: [http.DATE_LENGTH]u8
		date_value := http.date_format(date_text[:], time.now())

		if legacy {
			n, e = http1.response_head_encode_profile(buffer, stored, .Close, method, max_bytes = RESPONSE_HEADER_LIMIT, date = date_value)
		} else {
			n, e = http1.response_stream_head_encode(buffer, stored, profile, method, max_bytes = RESPONSE_HEADER_LIMIT, date = date_value)
		}

		if e != nil {
			stream_head_fault(task, stored.headers, profile, stored.content_length)
			return false
		}
	}

	state.chunked = producer.content_length < 0 && !legacy

	if !response_body_allowed(status, task.request.method) {
		if async.exchange_finish(&state.exchange) != nil {
			return false
		}
		state.terminal = true
	}

	task.output = {}
	if !multiplexed {
		task.output[0] = buffer[:n]
	}
	task.finish_after_write = true
	if task.observed {
		task.event.status = status
	}

	return stream_write_budget(task)
}

stream_head_fault :: proc(
	task: ^Connection_Task,
	fields: []Header,
	profile: http1.Response_Profile = .Close,
	content_length: i64 = -1,
) {
	observe_failure(task, .Protocol_Error)
	task.response_rejected = true

	if name, reason := response_header_fault(fields, profile, content_length); name != "" {
		log.errorf("Invalid HTTP response header %q: %s", name, reason)
	} else {
		log.error("Invalid HTTP stream response head")
	}
}

// Called after the peer accepted `count` stream bytes. A stream that inherited
// the response timeout earns a fresh stall window while it keeps the minimum
// average rate; a stream with its own timeout keeps that fixed lifetime.
stream_progress :: proc(task: ^Connection_Task, count: int) {
	state := task.streaming
	if state == nil || state.stall <= 0 {
		return
	}
	state.sent += i64(count)
	now := time.tick_now()
	next := time.tick_add(now, state.stall)
	allowed := time.tick_add(state.started, transfer_budget(state.stall, state.sent))

	if time.tick_diff(allowed, next) > 0 {
		next = allowed
	}

	if state.limit != (time.Tick{}) && time.tick_diff(state.limit, next) > 0 {
		next = state.limit
	}

	if time.tick_diff(state.expires, next) > 0 {
		state.expires = next
		state.deadline = async.deadline_after(&task.runtime.executor, time.tick_diff(now, next))
	}

	remaining := time.tick_diff(now, state.expires)
	arm_write_deadline(task, min(remaining, task.runtime.timeouts.response))
}

// Records the outcome when the stream budget or its request context has ended.
stream_interrupted :: proc(task: ^Connection_Task) -> bool {
	if deadline_expired(task.streaming.expires) {
		observe_failure(task, .Timeout)
		cancel_request_context(task.request.cancellation, .Deadline)
		return true
	}

	if request_cancelled(task.request.cancellation) {
		status := request_context_status(task.request.cancellation)
		observe_failure(task, .Timeout if status == .Deadline else .Cancelled)
		return true
	}

	return false
}

// Whether the producer still waits for the deadline it gave stream_wait. One
// task takes turns for every stream of an HTTP/2 or HTTP/3 connection, and
// must not ask this producer for more before then. The runtime clears timers
// before each turn, so the wait is armed again. A stream whose budget or
// request has ended is not held: produce_stream ends it.
stream_still_waiting :: proc(task: ^Connection_Task) -> bool {
	state := task.streaming
	if state.wait == {} {
		return false
	}
	if !deadline_expired(state.expires) && !request_cancelled(task.request.cancellation) {
		runtime := &task.runtime.executor
		if !async.deadline_expired(runtime, state.wait) && async.sleep_until_earlier(runtime, state.wait) == .Pending {
			return true
		}
	}
	state.wait = {}
	return false
}

produce_stream :: proc(task: ^Connection_Task) -> async.Resume_Result {
	state := task.streaming
	if stream_interrupted(task) {
		return .Done
	}
	io := Stream_IO {
		resources         = task.resource_operation,
		backing_allocator = task.request.backing_allocator,
		runtime           = &task.runtime.executor,
		cancellation      = task.request.cancellation,
		max_chunk_bytes   = state.max_chunk_bytes,
		_exchange         = &state.exchange,
		_deadline         = state.deadline,
	}

	step: Stream_Step
	{
		context.allocator = request_default_allocator(task)
		step = state.producer.next(state.producer.data, &io)
	}
	if stream_interrupted(task) {
		return .Done
	}

	switch step {
	case .Waiting:
		if !io._waiting || io._submitted {
			observe_failure(task, .Protocol_Error)
			return .Done
		}
		state.wait = io._wait

		return .Waiting
	case .Yield:
		if io._waiting || io._submitted {
			observe_failure(task, .Protocol_Error)
			return .Done
		}

		return .Yield
	case .Chunk:
		if !io._submitted || io._waiting {
			observe_failure(task, .Protocol_Error)
			return .Done
		}

		payload, ok := async.exchange_body(&state.exchange)

		if !ok {
			observe_failure(task, .Protocol_Error)
			return .Done
		}

		state.pending = true

		if state.chunked {
			size := strconv.write_uint(state.prefix[:], u64(len(payload)), 16)
			n := len(size)
			copy(state.prefix[n:], "\r\n")
			task.output = {state.prefix[:n + 2], payload, transmute([]u8)string("\r\n")}
		} else {
			task.output = {nil, payload, nil}
		}

		if !stream_write_budget(task) {
			return .Done
		}

		return .Yield
	case .Done:
		if io._submitted || io._waiting || async.exchange_finish(&state.exchange) != nil {
			observe_failure(task, .Protocol_Error)
			return .Done
		}

		state.terminal = true
		task.output = {}
		if state.chunked {
			task.output[0] = transmute([]u8)string("0\r\n\r\n")
		}

		if !stream_write_budget(task) {
			return .Done
		}

		return .Yield
	case .Failed:
		observe_failure(task, .IO_Error)
		return .Done
	}

	return .Done
}

// Called only after every output slice has finished its final socket use.
stream_write_complete :: proc(task: ^Connection_Task) -> (produce, ok: bool) {
	state := task.streaming

	if state.pending {
		state.pending = false

		context.allocator = request_default_allocator(task)
		if !async.exchange_release_body(&state.exchange) {
			observe_failure(task, .Protocol_Error)
			return false, false
		}
	}

	if !state.terminal {
		return true, true
	}

	if async.exchange_complete(&state.exchange) != nil {
		observe_failure(task, .Protocol_Error)
		return false, false
	}

	drop_response_stream(task)

	return false, true
}

// Returning an upgrade transfers data to the server even if the101 write fails.
// Resume runs serially on the existing connection task. It must not retain IO,
// adopt/close the native socket, block, or perform concurrent socket operations.
// Resume may migrate between worker threads. IO and prefetched slices are
// borrowed only during that call. Data must outlive the HTTP request arena.
// A provided drop runs exactly once outside internal locks after IO quiesces.
// With nil drop, the caller owns data and keeps it alive until serve returns.
Upgrade :: struct {
	data:   rawptr,
	resume: proc(data: rawptr, io: ^Upgrade_IO) -> async.Resume_Result,
	drop:   proc(data: rawptr),
}

Upgrade_IO :: struct {
	socket:       async.Socket,
	runtime:      ^async.Runtime,
	connection:   ^Connection,
	// A multiplexed stream uses these callbacks instead of a native socket.
	stream_data:  rawptr,
	stream_read:  proc(data: rawptr, dst: []u8, deadline: async.Deadline) -> (int, async.Error),
	stream_write: proc(data: rawptr, src: []u8, deadline: async.Deadline) -> (int, async.Error),
	stream_wait:  proc(data: rawptr, read, write: bool, deadline: async.Deadline) -> async.Error,
}

// Consume borrowed prefetched bytes only within this resume. The adapter sets
// connection.read_deadline along with its async deadline when changing budgets.
upgrade_read :: proc(io: ^Upgrade_IO, dst: []u8, deadline: async.Deadline) -> (int, async.Error) {
	if io.stream_read != nil {
		return io.stream_read(io.stream_data, dst, deadline)
	}

	if deadline_expired(io.connection.read_deadline) {
		return 0, .Deadline_Exceeded
	}

	if len(io.connection.read_buffer) > 0 {
		n := copy(dst, io.connection.read_buffer)
		io.connection.read_buffer = io.connection.read_buffer[n:]
		return n, {}
	}

	if io.connection._task == nil {
		if io.connection._secure {
			return 0, .Unsupported_Operation
		}
		n, err := async.read(io.socket, dst, deadline)
		return n, async.error_from_runtime(err)
	}

	return transport_read(io.connection._task, dst, deadline)
}

drop_upgrade :: proc(task: ^Connection_Task) {
	upgrade := task.upgrade
	task.upgrade = {}
	if upgrade.drop != nil {
		context.allocator = request_default_allocator(task)
		upgrade.drop(upgrade.data)
	}
}

// One call of the upgrade handler, as the application code it is.
resume_upgrade :: proc(task: ^Connection_Task, io: ^Upgrade_IO) -> async.Resume_Result {
	context.allocator = request_default_allocator(task)
	return task.upgrade.resume(task.upgrade.data, io)
}

// The allocator application code sees as context.allocator while it serves
// this request: the request's heap, unless the server names another one.
request_default_allocator :: proc(task: ^Connection_Task) -> mem.Allocator {
	if task.runtime != nil && task.runtime.config.handler_allocator.procedure != nil {
		return task.runtime.config.handler_allocator
	}
	return request_heap_allocator(task)
}

// Runs the drops of a response the server will not serve, as the application
// code they are.
discard_request_response :: proc(task: ^Connection_Task, response: ^Response) {
	context.allocator = request_default_allocator(task)
	discard_response(response)
}

// Callback borrows remain valid until resume returns, even after consumption.
upgrade_resume_finished :: proc(task: ^Connection_Task) {
	if len(task.connection.read_buffer) == 0 && task.upgrade_prefetched != nil {
		delete(task.upgrade_prefetched, connection_storage_allocator(task))
		task.upgrade_prefetched = nil
		task.connection.read_buffer = nil
	}
}

// Buffer must remain unchanged through the Pending result and terminal return.
upgrade_write :: proc(io: ^Upgrade_IO, src: []u8, deadline: async.Deadline) -> (int, async.Error) {
	if io.stream_write != nil {
		return io.stream_write(io.stream_data, src, deadline)
	}

	if io.connection._task == nil {
		if io.connection._secure {
			return 0, .Unsupported_Operation
		}
		n, err := async.write(io.socket, src, deadline)
		return n, async.error_from_runtime(err)
	}

	return transport_write(io.connection._task, src, deadline)
}
