package saba_offload

import async "shared:async"
import server "../core"
import rt "base:runtime"
import "core:mem"
import "core:time"

// Build runs only on the connection owner after successful work. It must copy
// every response byte into allocator before the job is released. It must not
// return another deferred response, block, or return job-owned continuations.
Build :: #type proc(data: rawptr, allocator: mem.Allocator) -> (server.Response, bool)
State :: struct {
	lane:            ^async.Offload_Pool,
	work:            async.Offload_Work,
	handle:          async.Offload_Handle,
	build:           Build,
	started:         bool,
	unmanaged_bytes: u64,
}
Notice :: struct {
	signal: async.Signal,
}

// Preserve the original procedure signature for existing callback tables.
response :: proc(
	lane: ^async.Offload_Pool,
	work: ^async.Offload_Work,
	build: Build,
	timeout: time.Duration = 0,
) -> (
	server.Response,
	bool,
) {
	return response_with_unmanaged_bytes(lane, work, build, timeout)
}

// Success transfers work immediately, even before submission on the first
// owner poll. Failure preserves work. The pool and host dependencies outlive
// every job, including non-interruptible work after connection shutdown.
response_with_unmanaged_bytes :: proc(
	lane: ^async.Offload_Pool,
	work: ^async.Offload_Work,
	build: Build,
	timeout: time.Duration = 0,
	unmanaged_bytes: u64 = 0,
) -> (
	server.Response,
	bool,
) {
	if lane == nil || work == nil || work.run == nil || (work.data != nil && work.drop == nil) || build == nil {
		return {}, false
	}
	state, error := new(State, rt.heap_allocator())
	if error != nil || state == nil {
		return {}, false
	}
	state.lane, state.work, state.build = lane, work^, build
	state.unmanaged_bytes = unmanaged_bytes
	work^ = {}
	return {deferred = {data = state, poll = poll_result, drop = drop, timeout = timeout}}, true
}

// A job that ran out of time answers 504, as a deferred response past its
// deadline does: the work may already have taken effect, and a 408 would invite
// the client to replay it. 408 is only for a request the server did not receive.
expired_response :: proc() -> server.Response {
	return {status = .Gateway_Timeout, close_connection = true}
}

// A job the pool would not take: out of time before it started, or no room.
admission_response :: proc(error: async.Offload_Error) -> server.Response {
	if error == .Expired {
		return {status = .Gateway_Timeout}
	}
	return {status = .Service_Unavailable}
}

wake :: proc(data: rawptr) {
	_ = async.signal_wake((cast(^Notice)data).signal)
}
drop_notice :: proc(data: rawptr) {
	notice := cast(^Notice)data
	async.signal_release(&notice.signal)
	free(notice, rt.heap_allocator())
}

start :: proc(state: ^State, io: ^server.Deferred_IO) -> async.Offload_Error {
	notice, error := new(Notice, rt.heap_allocator())
	if error != nil || notice == nil {
		return .Allocation_Failed
	}
	retained, ok := async.signal_retain(io.wake)

	if !ok {
		free(notice, rt.heap_allocator())
		return .Invalid_Config
	}

	notice.signal = retained
	notification := async.Offload_Notification{notice, wake, drop_notice}
	handle, admission := async.offload_submit_scoped(
		state.lane,
		&state.work,
		&notification,
		server.request_deadline(io.cancellation),
		io.resources,
		state.unmanaged_bytes,
	)

	if admission != .None {
		drop_notice(notice)
		return admission
	}

	state.handle, state.started = handle, true

	return .None
}

poll_result :: proc(data: rawptr, io: ^server.Deferred_IO) -> (server.Response, server.Deferred_Step) {
	state := cast(^State)data

	if !state.started {
		error := start(state, io)

		if error != .None {
			return admission_response(error), .Ready
		}
	}

	view, error := async.offload_poll(state.handle)
	if error != .None {
		return {}, .Failed
	}

	switch view.outcome {
	case .Pending:
		return {}, .Waiting
	case .Succeeded:
		response, ok := state.build(view.data, io.allocator)

		if !ok {
			server.discard_response(&response)
			return {}, .Failed
		}

		return response, .Ready
	case .Expired:
		return expired_response(), .Ready
	case .Cancelled:
		return {status = .Service_Unavailable, close_connection = true}, .Ready
	case .Failed:
		return {status = .Internal_Server_Error}, .Ready
	}

	return {}, .Failed
}

drop :: proc(data: rawptr) {
	state := cast(^State)data

	if state.started {
		_ = async.offload_cancel(state.handle)
		_ = async.offload_release(&state.handle)
	} else if state.work.drop != nil {
		state.work.drop(state.work.data)
	}

	free(state, rt.heap_allocator())
}
