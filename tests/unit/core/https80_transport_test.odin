package saba_core

import async "shared:async"
import tls "shared:async/tls"
import budget "shared:async/budget"
import "core:log"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
https80_secure_connection_and_detached_upgrade_never_use_raw_socket_helpers :: proc(t: ^testing.T) {
	conn := Connection {
		_secure = true,
	}

	data: [4]u8
	n, read_error := read_connection(&conn, data[:])
	testing.expect_value(t, n, 0)
	testing.expect(t, read_error != nil)
	sent, write_error := write_connection(&conn, []u8{1, 2})
	testing.expect_value(t, sent, 0)
	testing.expect(t, write_error != nil)
	io := Upgrade_IO {
		connection = &conn,
	}

	upgrade_n, upgrade_error := upgrade_read(&io, data[:], {})
	testing.expect_value(t, upgrade_n, 0)
	testing.expect(t, upgrade_error == .Unsupported_Operation)
	upgrade_n, upgrade_error = upgrade_write(&io, []u8{3}, {})
	testing.expect_value(t, upgrade_n, 0)
	testing.expect(t, upgrade_error == .Unsupported_Operation)
	conn.read_buffer = []u8{'p', 'r', 'e'}
	n, read_error = read_connection(&conn, data[:])
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(data[:n]), "pre")
	testing.expect_value(t, read_error, nil)
	n, read_error = read_connection(&conn, data[:])
	testing.expect_value(t, n, 0)
	testing.expect(t, read_error != nil)
}

@(test)
https80_phase_change_preserves_authenticated_staging_and_clears_only_internal_cancel :: proc(t: ^testing.T) {
	runtime: Server_Runtime
	assert(async.init(&runtime.executor, {workers = 1, task_capacity = 1, io_capacity = 1}) == nil)
	defer assert(async.destroy(&runtime.executor) == nil)

	for cancelled in ([]bool{false, true}) {
		state := TLS_State {
			read_started = true,
			read_done = true,
			read_phase = .Await_Response,
			read_deadline = {epoch = 1, at = 100},
			read = {result = {count = 6}},
		}

		if cancelled {
			state.read.result.err = net.Connection_Error.Cancelled
		}

		copy(state.input[:], "abcdef")
		task := Connection_Task {
			runtime   = &runtime,
			tls_state = &state,
			phase     = .Idle,
		}

		// A new request has a different deadline and may consume the already
		// authenticated prefix in several reads after the old arena is gone.
		deadline := async.deadline_after(&runtime.executor, time.Second)
		first, second: [3]u8
		n, error := transport_read(&task, first[:], deadline)
		testing.expect_value(t, n, 3)
		testing.expect(t, error == nil)
		testing.expect_value(t, string(first[:]), "abc")
		testing.expect(t, state.read_started && state.read_done)
		n, error = transport_read(&task, second[:], deadline)
		testing.expect_value(t, n, 3)
		testing.expect(t, error == nil)
		testing.expect_value(t, string(second[:]), "def")
		testing.expect(t, !state.read_started && !state.read_done && !state.read_retarget)
		testing.expect_value(t, state.input_at, 0)
		testing.expect_value(t, state.error, nil)
	}
}

@(test)
https80_retarget_never_hides_peer_close_or_protocol_failure :: proc(t: ^testing.T) {
	state := TLS_State {
		read_started = true,
		read_done = true,
		read_phase = .Await_Response,
		read = {result = {count = 0, err = net.Connection_Error.Peer_Closed}},
	}

	task := Connection_Task {
		tls_state = &state,
		phase     = .Idle,
	}

	data: [1]u8
	n, error := transport_read(&task, data[:], {})
	testing.expect_value(t, n, 0)
	testing.expect(t, error == .EOF)
	testing.expect_value(t, state.error, net.Network_Error(net.Connection_Error.Peer_Closed))
	testing.expect(t, !state.read_started && !state.read_done)
}

@(test)
https80_old_empty_cancel_or_timeout_retires_before_fresh_read_submission :: proc(t: ^testing.T) {
	for timeout in ([]bool{false, true}) {
		state := TLS_State {
			read_started = true,
			read_done = true,
			read_phase = .Await_Response,
			read = {result = {err = net.Connection_Error.Cancelled}},
		}

		if timeout {
			state.read.result.err = net.TCP_Recv_Error.Timeout
		}

		task := Connection_Task {
			tls_state = &state,
			phase     = .Headers,
		}

		data: [1]u8
		// No Core owner is installed in this pure fixture. A fresh submission
		// therefore fails; returning Pending would retain the obsolete read.
		n, error := transport_read(&task, data[:], {})
		testing.expect_value(t, n, 0)
		testing.expect(t, error != nil && error != .Pending)
		testing.expect(t, !state.read_started && !state.read_done && !state.read_retarget)
	}
}

@(test)
https80_transport_deadlines_reject_foreign_epochs_before_consuming_completions :: proc(t: ^testing.T) {
	runtime, foreign_runtime: Server_Runtime
	assert(async.init(&runtime.executor, {workers = 1, task_capacity = 1, io_capacity = 1}) == nil)
	defer assert(async.destroy(&runtime.executor) == nil)
	assert(async.init(&foreign_runtime.executor, {workers = 1, task_capacity = 1, io_capacity = 1}) == nil)
	defer assert(async.destroy(&foreign_runtime.executor) == nil)
	own := async.deadline_after(&runtime.executor, time.Second)
	other := async.deadline_after(&foreign_runtime.executor, time.Second)
	assert(own.epoch != 0 && other.epoch != 0 && own.epoch != other.epoch)
	state: TLS_State
	task := Connection_Task {
		runtime   = &runtime,
		tls_state = &state,
		phase     = .Headers,
	}

	for invalid in ([]async.Deadline{{at = 1}, {at = -1}, other}) {
		state = {
			read_started = true,
			read_done = true,
			read_phase = .Headers,
			read_deadline = own,
			read = {result = {count = 1}},
			write_started = true,
			write_done = true,
			write = {result = {count = 1}},
		}

		state.input[0] = 'x'
		testing.expect(t, !tls_deadline_valid(&task, invalid))
		data: [1]u8
		n, error := transport_read(&task, data[:], invalid)
		testing.expect_value(t, n, 0)
		testing.expect(t, error == async.General_Error.Invalid_Config)
		n, error = transport_write(&task, []u8{'w'}, invalid)
		testing.expect_value(t, n, 0)
		testing.expect(t, error == async.General_Error.Invalid_Config)
		testing.expect(t, state.read_started && state.read_done && !state.read_retarget)
		testing.expect(t, state.write_started && state.write_done)
		testing.expect_value(t, state.input_at, 0)
		testing.expect_value(t, state.error, nil)
		testing.expect_value(t, data[0], u8(0))
	}

	for valid in ([]async.Deadline{{}, own}) {
		state = {
			read_started = true,
			read_done = true,
			read_phase = .Headers,
			read_deadline = valid,
			read = {result = {count = 1}},
			write_started = true,
			write_done = true,
			write = {result = {count = 1}},
		}

		state.input[0] = 'x'
		testing.expect(t, tls_deadline_valid(&task, valid))
		data: [1]u8
		n, error := transport_read(&task, data[:], valid)
		testing.expect_value(t, n, 1)
		testing.expect(t, error == nil)
		testing.expect_value(t, data[0], u8('x'))
		n, error = transport_write(&task, []u8{'w'}, valid)
		testing.expect_value(t, n, 1)
		testing.expect(t, error == nil)
		testing.expect(t, !state.read_started && !state.read_done)
		testing.expect(t, !state.write_started && !state.write_done)
	}
}

@(test)
https80_handshake_callback_preserves_first_failure_and_retains_new_protocol_error :: proc(t: ^testing.T) {
	state := TLS_State {
		error = net.Connection_Error.Cancelled,
	}

	op := tls.Server_Async_Handshake_Operation {
		user_data = &state,
		err = net.Connection_Error.Closed,
	}

	tls_handshake_done(&op)
	testing.expect(t, state.handshake_done)
	testing.expect_value(t, state.error, net.Network_Error(net.Connection_Error.Cancelled))
	state = {}
	op = {
		user_data = &state,
		err = net.Connection_Error.Protocol_Failed,
	}

	tls_handshake_done(&op)
	testing.expect(t, state.handshake_done)
	testing.expect_value(t, state.error, net.Network_Error(net.Connection_Error.Protocol_Failed))
}

Read_EOF_Probe :: struct {
	calls: int,
	path:  string,
}

read_eof_handler :: proc(data: rawptr, _: ^Connection, request: ^Request) -> Response {
	probe := cast(^Read_EOF_Probe)data
	probe.calls += 1
	probe.path = request.path

	return {status = .OK, body = transmute([]u8)string("ok")}
}

Read_EOF_Fixture :: struct {
	runtime:   Server_Runtime,
	task:      Connection_Task,
	header:    [512]u8,
	emergency: [128]u8,
	probe:     Read_EOF_Probe,
	tls:       TLS_State,
}

read_eof_fixture_init :: proc(fixture: ^Read_EOF_Fixture) {
	fixture.runtime.logger = log.nil_logger()
	fixture.runtime.timeouts = resolve_timeouts({})
	assert(initialize_resources(&fixture.runtime))
	assert(async.init(&fixture.runtime.executor, {workers = 1, task_capacity = 1, io_capacity = 1}) == nil)
	fixture.runtime.config.handler = read_eof_handler
	fixture.runtime.config.handler_data = &fixture.probe
	fixture.task.runtime = &fixture.runtime
	fixture.task.initial_header = fixture.header[:]
	fixture.task.header = fixture.header[:]
	fixture.task.resource_emergency = fixture.emergency[:]
	fixture.task.tls_state = &fixture.tls
	assert(start_connection_resources(&fixture.task))
	init_connection_arena(&fixture.task)
}

read_eof_fixture_finish :: proc(fixture: ^Read_EOF_Fixture) {
	finish_request_context(&fixture.task)
	drop_deferred(&fixture.task)
	drop_response_stream(&fixture.task)
	drop_upgrade(&fixture.task)
	release_request_body(&fixture.task)
	mem.dynamic_arena_destroy(&fixture.task.arena)
	request_heap_release(&fixture.task)
	finish_operation_resources(&fixture.task)
	budget.binding_release(&fixture.task.resource_transport)
	_ = budget.close(fixture.task.resource_connection)
	budget.release_scope(&fixture.task.resource_connection)
	assert(async.destroy(&fixture.runtime.executor) == nil)
	budget.release_scope(&fixture.runtime.resources)
}

// The TLS completion shape: the last plaintext and peer close in one read.
// The request those bytes finish is dispatched, not dropped.
@(test)
read_finishing_with_eof_dispatches_the_completed_request :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 10 * time.Second)
	context.logger = log.nil_logger()
	fixture: Read_EOF_Fixture
	read_eof_fixture_init(&fixture)
	defer read_eof_fixture_finish(&fixture)

	request := "GET / HTTP/1.1\r\nHost: a\r\n\r\n"
	copy(fixture.tls.input[:], request)
	fixture.tls.read_started = true
	fixture.tls.read_done = true
	fixture.tls.read_phase = .Headers
	fixture.tls.read.result.count = len(request)
	fixture.tls.read.result.err = net.Connection_Error.Peer_Closed
	fixture.task.phase = .Headers

	_ = handle_http(&fixture.task)

	testing.expect_value(t, fixture.probe.calls, 1)
	testing.expect_value(t, fixture.probe.path, "/")
	testing.expect(t, strings.contains(string(fixture.task.output[0]), "200"))
}

// EOF alone, with nothing new in the buffer, is still a truncated body.
@(test)
incomplete_body_eof_with_no_new_bytes_is_still_bad_request :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 10 * time.Second)
	context.logger = log.nil_logger()
	fixture: Read_EOF_Fixture
	read_eof_fixture_init(&fixture)
	defer read_eof_fixture_finish(&fixture)

	body: [4]u8
	fixture.task.request.body = body[:]
	fixture.task.body_used = 0
	fixture.task.body_target = len(body)
	fixture.tls.read_started = true
	fixture.tls.read_done = true
	fixture.tls.read_phase = .Body
	fixture.tls.read.result.count = 0
	fixture.tls.read.result.err = net.Connection_Error.Peer_Closed
	fixture.task.phase = .Body

	_ = handle_http(&fixture.task)

	testing.expect_value(t, fixture.probe.calls, 0)
	testing.expect(t, strings.contains(string(fixture.task.output[0]), "400"))
}
