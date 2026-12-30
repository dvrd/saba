package saba_core

import async "shared:async"
import http3 "shared:async/http/v3"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// The wire layer calls at a request's headers and the body arrives afterwards.
// The handler still sees whole bodies: Saba collects them, within the limit
// and the budget of the request.

H3_Body_Server :: struct {
	using fixture: H3_Server_Fixture,
	identity:      [1]^async.Certificate,
	worker:        ^thread.Thread,
	calls:         int,
}

// Answers with the size of the body, whether it is the pattern that was sent,
// and the x-checksum trailer.
h3_body_handler :: proc(data: rawptr, _: ^Connection, request: ^Request) -> Response {
	server := cast(^H3_Body_Server)data
	sync.atomic_add(&server.calls, 1)
	intact := request.has_content_length && request.content_length == len(request.body)
	for value, index in request.body {
		intact &&= value == rb_pattern(index)
	}
	checksum := ""
	for trailer in request.trailers {
		if trailer.name == "x-checksum" {
			checksum = trailer.value
		}
	}

	text := fmt.aprintf("%d %v %s", len(request.body), intact, checksum, allocator = request.allocator)
	return {status = .OK, body = transmute([]u8)text}
}

h3_body_start :: proc(t: ^testing.T, server: ^H3_Body_Server, config: Server) -> int {
	server.identity = {https80_make_certificate(t)}
	server.config = config
	server.config.handler = h3_body_handler
	server.config.handler_data = server
	server.config.control = &server.control
	server.config.workers = 1
	server.config.http3.enabled = true
	server.config.http3.endpoint = {net.IP4_Loopback, 0}
	server.config.http3.certificates = server.identity[:]
	server.worker = thread.create_and_start_with_poly_data(server, proc(s: ^H3_Body_Server) {s.ok = serve(s.config)})
	until := time.tick_add(time.tick_now(), 60 * time.Second)

	for !server_ready(&server.control) && !thread.is_done(server.worker) && time.tick_diff(time.tick_now(), until) > 0 {
		time.sleep(time.Millisecond)
	}

	endpoint, ready := server_http3_endpoint(&server.control)
	return endpoint.port if ready else 0
}

h3_body_stop :: proc(server: ^H3_Body_Server) {
	stop_server(&server.control)
	thread.join(server.worker)
	thread.destroy(server.worker)
	async.certificate_destroy(server.identity[0])
}

// A body of size patterned octets. With a pause, the second half is held back
// for that long.
H3_Body_Upload :: struct {
	size, sent: int,
	pause:      time.Duration,
	resume_at:  time.Tick,
	trailers:   []http3.Field,
}

h3_body_next :: proc(data: rawptr, destination: []u8) -> (int, http3.Upload_Status) {
	upload := cast(^H3_Body_Upload)data
	stop := upload.size

	if upload.pause > 0 {
		half := upload.size / 2
		if upload.sent < half {
			stop = half
		} else if upload.resume_at == {} {
			upload.resume_at = time.tick_add(time.tick_now(), upload.pause)
			return 0, .Pending
		} else if time.tick_diff(time.tick_now(), upload.resume_at) > 0 {
			return 0, .Pending
		}
	}

	n := min(len(destination), stop - upload.sent)
	for &value, index in destination[:n] {
		value = rb_pattern(upload.sent + index)
	}
	upload.sent += n

	return n, .End if upload.sent == upload.size else .Data
}

h3_body_trailers :: proc(data: rawptr) -> []http3.Field {
	return (cast(^H3_Body_Upload)data).trailers
}

h3_body_post :: proc(port: int, upload: ^H3_Body_Upload, declared: bool, headers: []http3.Field = nil) -> http3.Client_Result {
	source := http3.Upload_Source {
		data           = upload,
		next           = h3_body_next,
		trailers       = h3_body_trailers,
		content_length = i64(upload.size) if declared else -1,
	}
	return h3_test_exchange(port, {method = "POST", target = "/", headers = headers, upload = &source}, 20 * time.Second)
}

// A body reaches the handler whole and unchanged, with or without a declared
// length, and its trailers with it. One of exactly the limit is served; one
// octet more is answered 413 without the handler.
@(test)
http3_request_bodies_reach_the_handler_whole_up_to_the_limit :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 120 * time.Second)
	LIMIT :: 300 * 1024
	server: H3_Body_Server
	port := h3_body_start(t, &server, {request_body_limit = proc(_: ^Request) -> int {return LIMIT}})
	defer h3_body_stop(&server)
	if !testing.expect(t, port > 0) {
		return
	}

	trailers := []http3.Field{{name = "x-checksum", value = "c0ffee"}}
	calls := 0

	// Around the first storage block, and past the 64 KiB that used to be the
	// engine's own limit.
	for size in ([]int{0, 1, REQUEST_BODY_INITIAL, REQUEST_BODY_INITIAL + 1, 100_000, LIMIT}) {
		for declared in ([]bool{true, false}) {
			upload := H3_Body_Upload{size = size, trailers = trailers}
			result := h3_body_post(port, &upload, declared)
			calls += 1
			testing.expectf(t, result.error == .None, "%d octets, declared %v: %s", size, declared, h3_test_error(&result))
			testing.expect_value(t, result.status, .OK)
			testing.expect_value(t, h3_test_body(&result), fmt.tprintf("%d true c0ffee", size))
			testing.expect_value(t, sync.atomic_load(&server.calls), calls)
		}
	}

	for declared in ([]bool{true, false}) {
		upload := H3_Body_Upload{size = LIMIT + 1}
		result := h3_body_post(port, &upload, declared)
		testing.expectf(t, result.error == .None, "over the limit, declared %v: %s", declared, h3_test_error(&result))
		testing.expect_value(t, result.status, .Content_Too_Large)
		testing.expect_value(t, sync.atomic_load(&server.calls), calls)
	}
}

// handler_timeout bounds the handler, not the upload before it.
@(test)
http3_slow_upload_does_not_run_down_the_handler_timeout :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	server: H3_Body_Server
	port := h3_body_start(t, &server, {handler_timeout = 500 * time.Millisecond})
	defer h3_body_stop(&server)
	if !testing.expect(t, port > 0) {
		return
	}

	upload := H3_Body_Upload{size = 2000, pause = 1500 * time.Millisecond}
	result := h3_body_post(port, &upload, true)
	testing.expect(t, result.error == .None, h3_test_error(&result))
	testing.expect_value(t, result.status, .OK)
	testing.expect_value(t, h3_test_body(&result), "2000 true ")
	testing.expect_value(t, sync.atomic_load(&server.calls), 1)
}

// A client that waits for 100 (Continue) gets it, and its body is taken.
@(test)
http3_expect_continue_is_answered_before_the_body :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	server: H3_Body_Server
	port := h3_body_start(t, &server, {})
	defer h3_body_stop(&server)
	if !testing.expect(t, port > 0) {
		return
	}

	roots: async.Cert_Pool
	added, failure := async.cert_pool_parse(&roots, transmute([]u8)string(HTTPS80_TEST_CERT))
	assert(added && failure == nil)
	defer async.cert_pool_destroy(&roots)
	pool := new(http3.Pool)
	defer {
		http3.pool_close(pool)
		free(pool)
	}

	// Half of one octet is none: the whole body waits, so the server has to
	// ask for it.
	upload := H3_Body_Upload{size = 1, pause = 200 * time.Millisecond}
	source := http3.Upload_Source {
		data           = &upload,
		next           = h3_body_next,
		content_length = 1,
	}
	result: http3.Client_Result
	http3.pool_exchange_request(
		&result,
		pool,
		{net.IP4_Loopback, port},
		"synthetic.invalid",
		{
			method = "POST",
			target = "/",
			authority = "synthetic.invalid",
			headers = []http3.Field{{name = "expect", value = "100-continue"}},
			upload = &source,
		},
		roots.roots[:roots.count],
		time.time_add(time.now(), 20 * time.Second),
	)
	testing.expect(t, result.error == .None, h3_test_error(&result))
	testing.expect_value(t, result.status, .OK)
	testing.expect_value(t, h3_test_body(&result), "1 true ")

	interim := 0
	for slot in pool.slots {
		if slot.client != nil {
			interim += slot.client.informational
		}
	}
	testing.expect_value(t, interim, 1)
}

// The body is charged to its request. One the budget cannot hold is answered
// 503 without the handler, as over HTTP/1.1 and HTTP/2.
@(test)
http3_upload_past_the_requests_budget_is_answered :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	server: H3_Body_Server
	port := h3_body_start(
		t,
		&server,
		{
			resources = {operation_limits = async.Budget_Limits{200 * mem.Kilobyte, 1, 1}},
			request_body_limit = proc(_: ^Request) -> int {return mem.Megabyte},
		},
	)
	defer h3_body_stop(&server)
	if !testing.expect(t, port > 0) {
		return
	}

	fits := H3_Body_Upload{size = 120 * mem.Kilobyte}
	result := h3_body_post(port, &fits, true)
	testing.expect(t, result.error == .None, h3_test_error(&result))
	testing.expect_value(t, h3_test_body(&result), fmt.tprintf("%d true ", fits.size))

	over := H3_Body_Upload{size = 400 * mem.Kilobyte}
	result = h3_body_post(port, &over, true)
	testing.expect(t, result.error == .None, h3_test_error(&result))
	testing.expect_value(t, result.status, .Service_Unavailable)
	testing.expect_value(t, sync.atomic_load(&server.calls), 1)
}

// The 503 is built from the budget the body filled, so the body goes first.
// The fills end on both sides of the request arena's 16 KiB block: at some of
// them the answer needs a new one.
@(test)
http3_refused_upload_is_answered_when_the_arena_is_full :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	@(static) fill: int
	server: H3_Body_Server
	port := h3_body_start(
		t,
		&server,
		{
			resources = {operation_limits = async.Budget_Limits{200 * mem.Kilobyte, 1, 1}},
			request_body_limit = proc(request: ^Request) -> int {
				for left := sync.atomic_load(&fill); left > 0; left -= 64 {
					_, _ = make([]u8, 64, request.allocator)
				}
				return mem.Megabyte
			},
		},
	)
	defer h3_body_stop(&server)
	if !testing.expect(t, port > 0) {
		return
	}

	for size := 15 * mem.Kilobyte; size <= 17 * mem.Kilobyte; size += 64 {
		sync.atomic_store(&fill, size)
		over := H3_Body_Upload{size = 400 * mem.Kilobyte}
		result := h3_body_post(port, &over, true)
		testing.expectf(
			t,
			result.error == .None && result.status == .Service_Unavailable,
			"%d octets filled: %v %s",
			size,
			result.status,
			h3_test_error(&result),
		)
	}
	testing.expect_value(t, sync.atomic_load(&server.calls), 0)
}
