package saba_core

import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import async "shared:async"
import http3 "shared:async/http/v3"

// A producer that waits with stream_wait is not asked for more before its
// deadline. One task serves every stream of an HTTP/2 or HTTP/3 connection
// and takes turns for all of them; a producer that counts its calls, and not
// the time, would answer early if one of those turns asked it again.

STREAM_WAIT_PAUSE :: 100 * time.Millisecond
// The pause less what a timer may fire early by.
STREAM_WAIT_LEAST :: 90 * time.Millisecond

// Waits once, then sends its body on the next call, whenever that comes.
Stream_Wait_Probe :: struct {
	calls:   int,
	first:   time.Tick,
	// How long after the first call the second came.
	elapsed: time.Duration,
	sent:    bool,
}

stream_wait_probe_next :: proc(data: rawptr, io: ^Stream_IO) -> Stream_Step {
	probe := cast(^Stream_Wait_Probe)data
	if probe.sent {
		return .Done
	}
	calls := sync.atomic_add(&probe.calls, 1) + 1
	if calls == 1 {
		probe.first = time.tick_now()
		_ = stream_wait(io, async.deadline_after(io.runtime, STREAM_WAIT_PAUSE))
		return .Waiting
	}
	sync.atomic_store(&probe.elapsed, time.tick_since(probe.first))
	chunk, error := async.owned_copy_bounded(transmute([]u8)string("waited"), 6, io.backing_allocator)
	if error != nil {
		return .Failed
	}
	if stream_submit(io, &chunk) != .Accepted {
		async.owned_destroy(&chunk)
		return .Failed
	}
	probe.sent = true
	return .Chunk
}

stream_wait_probe_response :: proc(probe: ^Stream_Wait_Probe) -> Response {
	return {
		status = .OK,
		stream = {
			data = probe,
			next = stream_wait_probe_next,
			drop = proc(_: rawptr) {},
			content_length = -1,
			timeout = time.Minute,
		},
	}
}

stream_wait_probe_expect :: proc(t: ^testing.T, probe: ^Stream_Wait_Probe) {
	testing.expect_value(t, sync.atomic_load(&probe.calls), 2)
	elapsed := sync.atomic_load(&probe.elapsed)
	testing.expectf(
		t,
		elapsed >= STREAM_WAIT_LEAST,
		"the producer was asked again %v after it waited for %v",
		elapsed,
		STREAM_WAIT_PAUSE,
	)
}

H3SW_Server :: struct {
	config:  Server,
	control: Server_Control,
	ok:      bool,
	probe:   Stream_Wait_Probe,
}

@(test)
http3_waiting_producer_is_not_asked_before_its_deadline :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, time.Minute)
	store := h3_limits_certificate()
	defer async.certificate_destroy(store)
	store_slot := [1]^async.Certificate{store}
	fixture: H3SW_Server
	fixture.config = {
		handler = proc(data: rawptr, _: ^Connection, _: ^Request) -> Response {
			return stream_wait_probe_response(&(cast(^H3SW_Server)data).probe)
		},
		handler_data = &fixture,
		control = &fixture.control,
		workers = 1,
		http3 = {enabled = true, endpoint = {net.IP4_Loopback, 0}, certificates = store_slot[:]},
	}
	worker := thread.create_and_start_with_poly_data(&fixture, proc(f: ^H3SW_Server) {f.ok = serve(f.config)})
	defer thread.destroy(worker)
	defer {
		stop_server(&fixture.control)
		thread.join(worker)
	}
	// A startup bound only.
	until := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server_ready(&fixture.control) && !thread.is_done(worker) && time.tick_diff(time.tick_now(), until) > 0 {
		time.sleep(time.Millisecond)
	}
	endpoint, ready := server_http3_endpoint(&fixture.control)
	if !testing.expect(t, ready && endpoint.port > 0) {
		return
	}
	roots: async.Cert_Pool
	added, failure := async.cert_pool_parse(&roots, #load("../../tests/fixtures/tls/localhost.pem"))
	defer async.cert_pool_destroy(&roots)
	if !testing.expect(t, added && failure == nil) {
		return
	}
	pool := new(http3.Pool)
	defer {
		http3.pool_close(pool)
		free(pool)
	}
	result := http3.pool_exchange_request(
		pool,
		{net.IP4_Loopback, endpoint.port},
		"127.0.0.1",
		{method = "GET", target = "/waits", authority = "127.0.0.1"},
		roots.roots[:roots.count],
		time.time_add(time.now(), 10 * time.Second),
	)
	testing.expect(t, result.error == .None, h3_test_error(&result))
	testing.expect_value(t, result.status, 200)
	testing.expect_value(t, h3_test_body(&result), "waited")
	stream_wait_probe_expect(t, &fixture.probe)
}
