package saba_core

import async "shared:async"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"

// A request body is charged once while it grows. Storage that was charged for
// the outgrown block beside the new one stopped a body at half its request's
// budget, and over HTTP/2, where the outgrown blocks stayed until the request
// ended, well below that.

RB_BUDGET :: mem.Megabyte

rb_pattern :: proc(index: int) -> u8 {
	return u8(index * 7 + 3)
}

// The body's storage grows until the request's budget is full, never past it,
// and keeps what arrived through every move.
@(test)
request_body_fills_the_requests_budget :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture, {operation_limits = async.Budget_Limits{RB_BUDGET, 1, 1}})
	defer resource_test_finish(&fixture)
	task := &fixture.task
	defer release_request_body(task)

	// The application allows more than the request's budget holds.
	target := 4 * RB_BUDGET
	used := 0
	growth := Body_Growth.Grown
	for growth == .Grown {
		for index in used ..< len(task.request.body) {
			task.request.body[index] = rb_pattern(index)
		}
		used = len(task.request.body)
		growth = request_body_reserve(task, used + 1, used, target)
	}
	testing.expect_value(t, growth, Body_Growth.Refused)
	testing.expectf(t, used > RB_BUDGET * 7 / 8, "the body stopped at %d bytes of a budget of %d", used, RB_BUDGET)

	intact := true
	for value, index in task.request.body[:used] {
		intact &&= value == rb_pattern(index)
	}
	testing.expect(t, intact, "the body changed while its storage grew")

	view, error := async.budget_snapshot(task.resource_operation)
	assert(error == .None)
	testing.expect(t, view.used.bytes >= u64(used) && view.peak.bytes <= RB_BUDGET)
	testing.expectf(t, view.rejected == 1, "%d refusals for one body that outgrew its budget", view.rejected)

	// A body the storage has room for is taken after the refusal, too.
	testing.expect_value(t, request_body_reserve(task, used, used, target), Body_Growth.Grown)

	release_request_body(task)
	after, _ := async.budget_snapshot(task.resource_operation)
	testing.expectf(t, after.used.bytes < 64 * mem.Kilobyte, "%d bytes still charged after the body was released", after.used.bytes)
	testing.expect(t, task.body_store == nil && task.request.body == nil)
}

// A known length is the ceiling: storage reaches it exactly and reports that
// it is full.
@(test)
request_body_storage_stops_at_its_target :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	task := &fixture.task
	defer release_request_body(task)

	TARGET :: 100_000
	for len(task.request.body) < TARGET {
		used := len(task.request.body)
		if !testing.expect_value(t, request_body_reserve(task, used + 1, used, TARGET), Body_Growth.Grown) {
			return
		}
		testing.expect(t, len(task.request.body) <= max(2 * used, REQUEST_BODY_INITIAL), "storage more than doubled")
	}
	testing.expect_value(t, len(task.request.body), TARGET)
	testing.expect_value(t, request_body_reserve(task, TARGET + 1, TARGET, TARGET), Body_Growth.Full)
}

// A handler that answers with the request's own body, or a part of it, gets
// it sent from where it is: the storage is the request's and already charged.
@(test)
request_body_handed_back_is_sent_from_its_storage :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	task := &fixture.task
	defer release_request_body(task)

	SIZE :: 200_000
	testing.expect_value(t, request_body_reserve(task, SIZE, 0, SIZE), Body_Growth.Grown)
	body := task.request.body[:SIZE]
	before, _ := async.budget_snapshot(task.resource_operation)

	response := Response {
		status = .OK,
		body   = body,
	}
	testing.expect(t, resource_copy_response(task, &response))
	testing.expect(t, raw_data(response.body) == raw_data(body), "the request's own body was copied")

	response = {
		status = .OK,
		body   = body[1000:2000],
	}
	testing.expect(t, resource_copy_response(task, &response))
	testing.expect(t, raw_data(response.body) == raw_data(body[1000:]), "a part of the request's own body was copied")

	after, _ := async.budget_snapshot(task.resource_operation)
	testing.expect_value(t, after.used.bytes, before.used.bytes)
}

// One request to the server of fixture with a body of size bytes; the status
// and the response body.
rb_post :: proc(endpoint: net.Endpoint, path: string, size: int) -> (status: string, body: string) {
	payload := make([]u8, size)
	defer delete(payload)
	for &value, index in payload {
		value = rb_pattern(index)
	}
	head := fmt.tprintf("POST %s HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: %d\r\n\r\n", path, size)
	client := h1_dial(endpoint)
	defer net.close(client)
	h1_send(client, head)
	// The server may answer and close before it has taken the whole body.
	_, _ = net.send_tcp(client, payload)
	received := h1_read_all(client)
	defer delete(received)
	text := strings.clone(string(received[:]), context.temp_allocator)
	if len(text) < 12 {
		return "", ""
	}
	at := strings.index(text, "\r\n\r\n")
	if at < 0 {
		return text[9:12], ""
	}
	return text[9:12], text[at + 4:]
}

// Over HTTP/1.1 a body larger than half the request's budget is served, and
// one larger than the budget is refused with a 503.
@(test)
http1_upload_may_fill_the_requests_budget :: proc(t: ^testing.T) {
	fixture: RM_Server
	endpoint, ready := rm_start(
		&fixture,
		{
			resources = {operation_limits = async.Budget_Limits{RB_BUDGET, 1, 1}},
			request_body_limit = proc(_: ^Request) -> int {return 4 * RB_BUDGET},
		},
	)
	defer rm_stop(&fixture)
	if !testing.expect(t, ready) {
		return
	}

	SIZE :: RB_BUDGET * 3 / 4
	status, body := rb_post(endpoint, "/size", SIZE)
	testing.expect_value(t, status, "200")
	testing.expect_value(t, body, fmt.tprintf("%d", SIZE))

	status, _ = rb_post(endpoint, "/size", 2 * RB_BUDGET)
	testing.expect_value(t, status, "503")
}

// Over HTTP/2 the outgrown blocks used to stay until the request ended. A
// body of 60 KiB needed 131 KiB of budget; it now needs its own size once,
// and is echoed from where it is.
@(test)
h2_upload_is_stored_once :: proc(t: ^testing.T) {
	state := H2W_Server {
		limit     = 1,
		idle      = H2W_PATIENCE,
		operation = 100 * mem.Kilobyte,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		SIZE :: 60 * mem.Kilobyte
		status, echoed, reset := rb_h2_post(t, peer, "/echo", SIZE)
		defer delete(echoed)
		testing.expect(t, !reset, "the upload was reset")
		testing.expect_value(t, status, "200")
		if testing.expect_value(t, len(echoed), SIZE) {
			intact := true
			for value, index in echoed {
				intact &&= value == rb_pattern(index)
			}
			testing.expect(t, intact, "the echoed body differs from the request body")
		}
	})
}

// A body the request's budget cannot hold is answered 503, as over HTTP/1.1.
// It used to be reset with CANCEL and no status.
@(test)
h2_upload_past_the_requests_budget_is_answered :: proc(t: ^testing.T) {
	state := H2W_Server {
		limit     = 1,
		idle      = H2W_PATIENCE,
		operation = 40 * mem.Kilobyte,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		status, echoed, reset := rb_h2_post(t, peer, "/echo", 60 * mem.Kilobyte)
		defer delete(echoed)
		testing.expect(t, !reset, "the upload was reset before it was answered")
		testing.expect_value(t, status, "503")
	})
}

// Posts size patterned bytes on stream 1, within the peer's first window, and
// reads the answer: its status, its body, and whether the stream was reset
// before any status arrived.
rb_h2_post :: proc(t: ^testing.T, peer: ^H2W_Peer, path: string, size: int) -> (status: string, body: [dynamic]u8, reset: bool) {
	assert(size < 65535)
	payload := make([]u8, size)
	defer delete(payload)
	for &value, index in payload {
		value = rb_pattern(index)
	}
	wire: [dynamic]u8
	defer delete(wire)
	h2w_headers(&wire, 1, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", path}})
	for at := 0; at < size; at += 16384 {
		end := min(size, at + 16384)
		h2w_frame(&wire, 0, 0x1 if end == size else 0, 1, payload[at:end])
	}
	if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
		return
	}
	decoder: H2W_Decoder
	h2w_decoder_init(&decoder)
	defer h2w_decoder_destroy(&decoder)
	for {
		frame, ok := h2w_next(peer, true)
		if !ok || frame.kind == 7 {
			return
		}
		if frame.stream != 1 {
			continue
		}
		switch frame.kind {
		case 1:
			if fields, decoded := h2w_decode(&decoder, frame); decoded {
				if value, found := h2w_field(fields, ":status"); found {
					status = strings.clone(value, context.temp_allocator)
				}
			}
		case 0:
			append(&body, ..frame.payload)
		case 3:
			reset = status == ""
			return
		}
		if frame.flags & 1 != 0 && frame.kind <= 1 {
			return
		}
	}
}

// The entries of a SETTINGS frame, by identifier.
rb_setting :: proc(frame: H2W_Frame, identifier: u16) -> (value: u32, found: bool) {
	payload := frame.payload
	for at := 0; at + 6 <= len(payload); at += 6 {
		if u16(payload[at]) << 8 | u16(payload[at + 1]) == identifier {
			value = u32(payload[at + 2]) << 24 | u32(payload[at + 3]) << 16 | u32(payload[at + 4]) << 8 | u32(payload[at + 5])
			found = true
		}
	}
	return
}

// Sends a body of size bytes on stream 1 in one write, without waiting for
// any credit, and reads until the stream or the connection ends: the status,
// the response body, and the error code of a reset or GOAWAY (-1 when none).
// settings is the server's SETTINGS_INITIAL_WINDOW_SIZE; first is the first
// credit it gave the connection, and largest the largest it gave the stream.
RB_Burst :: struct {
	status:                   string,
	body:                     string,
	code:                     int,
	settings, first, largest: int,
}

rb_h2_burst :: proc(t: ^testing.T, peer: ^H2W_Peer, size: int) -> (result: RB_Burst) {
	result.code = -1
	result.settings = H2_MIN_RECEIVE_WINDOW
	payload := make([]u8, size)
	defer delete(payload)
	wire: [dynamic]u8
	defer delete(wire)
	h2w_headers(&wire, 1, false, {{":method", "POST"}, {":scheme", "https"}, {":authority", "localhost"}, {":path", "/length"}})
	for at := 0; at < size; at += 16384 {
		end := min(size, at + 16384)
		h2w_frame(&wire, 0, 0x1 if end == size else 0, 1, payload[at:end])
	}
	if !testing.expect(t, h2w_preface(peer) && h2w_send(peer, wire[:])) {
		return
	}
	decoder: H2W_Decoder
	h2w_decoder_init(&decoder)
	defer h2w_decoder_destroy(&decoder)
	body: [dynamic]u8
	defer delete(body)
	for {
		frame, ok := h2w_next(peer, true)
		if !ok {
			break
		}
		switch {
		case frame.kind == 4 && frame.flags & 1 == 0:
			if value, found := rb_setting(frame, 4); found {
				result.settings = int(value)
			}
		case frame.kind == 8 && len(frame.payload) == 4:
			credit := int(u32(frame.payload[0]) << 24 | u32(frame.payload[1]) << 16 | u32(frame.payload[2]) << 8 | u32(frame.payload[3]))
			if frame.stream == 0 && result.first == 0 {
				result.first = credit
			}
			if frame.stream == 1 {
				result.largest = max(result.largest, credit)
			}
		case frame.kind == 7 || frame.kind == 3 && frame.stream == 1:
			result.code = int(h2w_code(frame))
			result.body = strings.clone(string(body[:]), context.temp_allocator)
			return
		case frame.kind == 1 && frame.stream == 1:
			if fields, decoded := h2w_decode(&decoder, frame); decoded {
				if value, found := h2w_field(fields, ":status"); found {
					result.status = strings.clone(value, context.temp_allocator)
				}
			}
		case frame.kind == 0 && frame.stream == 1:
			append(&body, ..frame.payload)
		}
		if frame.stream == 1 && frame.kind <= 1 && frame.flags & 1 != 0 {
			break
		}
	}
	result.body = strings.clone(string(body[:]), context.temp_allocator)
	return
}

// A client may have a megabyte under way before the server returns credit:
// the server says so in its SETTINGS and opens the connection window to match
// at once. With the protocol's 65535 an upload moved one window per round
// trip.
@(test)
h2_server_advertises_a_megabyte_of_receive_window :: proc(t: ^testing.T) {
	state := H2W_Server {
		limit = 1,
		idle  = H2W_PATIENCE,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		SIZE :: 900 * mem.Kilobyte
		result := rb_h2_burst(t, peer, SIZE)
		testing.expect_value(t, result.settings, H2_RECEIVE_WINDOW)
		testing.expect_value(t, result.first, H2_RECEIVE_WINDOW - H2_MIN_RECEIVE_WINDOW)
		testing.expect_value(t, result.code, -1)
		testing.expect_value(t, result.status, "200")
		testing.expect_value(t, result.body, fmt.tprintf("%d", SIZE))
	})
}

// A server configured with the protocol's own window advertises nothing
// larger: no SETTINGS entry beyond it, no opening of the connection window,
// and credit that comes back in parts of that window.
@(test)
h2_configured_receive_window_is_the_one_advertised :: proc(t: ^testing.T) {
	state := H2W_Server {
		limit  = 1,
		idle   = H2W_PATIENCE,
		window = H2_MIN_RECEIVE_WINDOW,
	}
	h2w_run(t, &state, proc(t: ^testing.T, state: ^H2W_Server, peer: ^H2W_Peer) {
		SIZE :: 900 * mem.Kilobyte
		result := rb_h2_burst(t, peer, SIZE)
		testing.expect_value(t, result.settings, H2_MIN_RECEIVE_WINDOW)
		testing.expectf(t, result.first > 0 && result.first <= H2_MIN_RECEIVE_WINDOW, "the first connection credit was %d", result.first)
		testing.expectf(t, result.largest > 0 && result.largest <= H2_MIN_RECEIVE_WINDOW, "the largest stream credit was %d", result.largest)
		testing.expect_value(t, result.status, "200")
		testing.expect_value(t, result.body, fmt.tprintf("%d", SIZE))
	})
}
