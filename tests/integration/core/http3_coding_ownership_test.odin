package saba_core

import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import async "shared:async"
import http3 "shared:async/http/v3"

// An HTTP/3 coding job holds no application callback: a response the server
// abandons while its job is on the coding worker is dropped by the server, on
// its own thread and with the request's heap. A job the coding queue refuses
// leaves the response uncompressed.

H3_OWNERSHIP_PLAIN :: 4096

// Globals, not request memory: the drop must be observable even if it ran
// after the request heap was freed.
h3_ownership_marker: int
h3_ownership_handler_allocator: H3_Allocator_Probe
h3_ownership_drop_allocator: H3_Allocator_Probe
h3_ownership_drops: int
h3_ownership_drop_thread: int
h3_ownership_pool_thread: int
h3_ownership_held: bool
h3_ownership_release: bool
h3_ownership_armed: bool

H3_Allocator_Probe :: struct {
	procedure: rawptr,
	data:      rawptr,
}

h3_ownership_handler :: proc(_: rawptr, _: ^Connection, request: ^Request) -> Response {
	headers, err := make([]Header, 1, request.allocator)
	if err != nil {
		return {status = .Internal_Server_Error}
	}
	headers[0] = {"Content-Type", "text/plain"}
	h3_ownership_handler_allocator = {rawptr(context.allocator.procedure), context.allocator.data}
	return {
		status = .OK,
		headers = headers,
		stream = {
			data = &h3_ownership_marker,
			next = proc(_: rawptr, io: ^Stream_IO) -> Stream_Step {
				if stream_wait(io, async.deadline_after(io.runtime, 5 * time.Second)) == .Pending {
					return .Waiting
				}
				return .Failed
			},
			drop = proc(_: rawptr) {
				h3_ownership_drop_allocator = {rawptr(context.allocator.procedure), context.allocator.data}
				sync.atomic_store(&h3_ownership_drop_thread, sync.current_thread_id())
				sync.atomic_add(&h3_ownership_drops, 1)
			},
			content_length = H3_OWNERSHIP_PLAIN,
		},
	}
}

// Holds the coding worker once, until the test lets it go (bounded).
h3_ownership_hold :: proc() {
	if !sync.atomic_exchange(&h3_ownership_armed, false) {
		return
	}
	sync.atomic_store(&h3_ownership_pool_thread, sync.current_thread_id())
	sync.atomic_store(&h3_ownership_held, true)
	until := time.tick_add(time.tick_now(), 30 * time.Second)
	for !sync.atomic_load(&h3_ownership_release) && time.tick_diff(time.tick_now(), until) > 0 {
		time.sleep(time.Millisecond)
	}
}

h3_ownership_wait :: proc(flag: ^int, limit: time.Duration) -> bool {
	until := time.tick_add(time.tick_now(), limit)
	for sync.atomic_load(flag) == 0 && time.tick_diff(time.tick_now(), until) > 0 {
		time.sleep(time.Millisecond)
	}
	return sync.atomic_load(flag) != 0
}

@(test)
http3_abandoned_coding_job_leaves_the_stream_drop_to_the_server :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 2 * time.Minute)
	h3_ownership_drops = 0
	h3_ownership_drop_thread = 0
	h3_ownership_pool_thread = 0
	h3_ownership_held = false
	h3_ownership_release = false
	h3_ownership_armed = true
	http3_coding_hold_for_test = h3_ownership_hold
	defer {
		sync.atomic_store(&h3_ownership_armed, false)
		sync.atomic_store(&h3_ownership_release, true)
	}

	store := https80_make_certificate(t)
	defer async.certificate_destroy(store)
	store_slot := [1]^async.Certificate{store}
	fixture: H3_Server_Fixture
	fixture.config = {
		handler = h3_ownership_handler,
		control = &fixture.control,
		workers = 1,
		http3 = {enabled = true, endpoint = {net.IP4_Loopback, 0}, certificates = store_slot[:]},
	}
	worker := thread.create_and_start_with_poly_data(&fixture, proc(f: ^H3_Server_Fixture) {f.ok = serve(f.config)})
	assert(worker != nil)
	stopped := false
	defer {
		sync.atomic_store(&h3_ownership_release, true)
		if !stopped {
			stop_server(&fixture.control)
		}
		thread.join(worker)
		thread.destroy(worker)
		http3_coding_hold_for_test = nil
		testing.expect(t, fixture.ok)
	}
	until := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server_ready(&fixture.control) && time.tick_diff(time.tick_now(), until) > 0 {
		thread.yield()
	}
	endpoint, ready := server_http3_endpoint(&fixture.control)
	if !testing.expect(t, ready && endpoint.port > 0) {
		return
	}

	client := new(H3_Test_Client)
	defer free(client)
	gzip_fields := [1]http3.Field{{name = "accept-encoding", value = "gzip"}}
	client^ = {endpoint = endpoint, timeout = 10 * time.Second}
	client.request.target = "/stream"
	client.request.headers = gzip_fields[:]
	h3_test_client_start(client)
	held_until := time.tick_add(time.tick_now(), 10 * time.Second)
	for !sync.atomic_load(&h3_ownership_held) && time.tick_diff(time.tick_now(), held_until) > 0 {
		time.sleep(time.Millisecond)
	}
	h3_test_client_cancel(client)
	if !testing.expect(t, sync.atomic_load(&h3_ownership_held), "the coding job reached the worker") {
		return
	}

	// The request is torn down while its job is on the worker: by the peer, or
	// else by the server stopping.
	if !h3_ownership_wait(&h3_ownership_drops, 5 * time.Second) {
		stop_server(&fixture.control)
		stopped = true
		_ = h3_ownership_wait(&h3_ownership_drops, 5 * time.Second)
	}
	sync.atomic_store(&h3_ownership_release, true)
	// A drop left to the job would run now, on the worker.
	_ = h3_ownership_wait(&h3_ownership_drops, 5 * time.Second)
	time.sleep(100 * time.Millisecond)

	testing.expect_value(t, sync.atomic_load(&h3_ownership_drops), 1)
	testing.expect(
		t,
		sync.atomic_load(&h3_ownership_drop_thread) != sync.atomic_load(&h3_ownership_pool_thread),
		"the stream drop ran on the server, not on the coding worker",
	)
	testing.expect(t, h3_ownership_drop_allocator == h3_ownership_handler_allocator, "the stream drop ran with the request's heap")
}

@(test)
http3_full_coding_queue_sends_the_response_uncompressed :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	http3_coding_refuse_for_test = true
	defer http3_coding_refuse_for_test = false

	store := https80_make_certificate(t)
	defer async.certificate_destroy(store)
	store_slot := [1]^async.Certificate{store}
	fixture: H3_Server_Fixture
	fixture.config = {
		handler = h3_coding_handler,
		control = &fixture.control,
		workers = 1,
		http3 = {enabled = true, endpoint = {net.IP4_Loopback, 0}, certificates = store_slot[:]},
	}
	worker := thread.create_and_start_with_poly_data(&fixture, proc(f: ^H3_Server_Fixture) {f.ok = serve(f.config)})
	assert(worker != nil)
	defer {
		stop_server(&fixture.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, fixture.ok)
	}
	until := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server_ready(&fixture.control) && time.tick_diff(time.tick_now(), until) > 0 {
		thread.yield()
	}
	endpoint, ready := server_http3_endpoint(&fixture.control)
	if !testing.expect(t, ready && endpoint.port > 0) {
		return
	}

	plain := coding_repeat(H3_CODING_PLAIN, context.temp_allocator)
	client := new(H3_Test_Client)
	defer free(client)
	gzip_fields := [1]http3.Field{{name = "accept-encoding", value = "gzip"}}
	h3_coding_exchange(client, endpoint, "/text", gzip_fields[:])
	result := &client.result
	testing.expect(t, result.error == .None, h3_test_error(result))
	testing.expect_value(t, result.status, 200)
	testing.expect_value(t, h3_test_body(result), string(plain))
	_, coded := h3_coding_header(result, "content-encoding")
	testing.expect(t, !coded)
	vary, varied := h3_coding_header(result, "vary")
	testing.expect(t, varied && vary == "Accept-Encoding", vary)
}
