package saba_core

import async "shared:async"
import "core:fmt"
import "core:net"
import "core:testing"
import "core:thread"
import "core:time"
import http3 "shared:async/http/v3"

// Above GZIP_MIN_BYTES and under the 1 MiB coding window. Repetitive text so gzip shrinks it.
H3_CODING_PLAIN :: 2048

h3_coding_handler :: proc(_: rawptr, _: ^Connection, request: ^Request) -> Response {
	body := coding_repeat(H3_CODING_PLAIN, context.allocator)
	if body == nil {
		return {status = .Internal_Server_Error}
	}
	headers, err := make([]Header, 1, request.allocator)
	if err != nil {
		return {status = .Internal_Server_Error}
	}
	headers[0] = {"Content-Type", "text/plain"}
	return {
		status   = .OK,
		headers  = headers,
		body     = body,
		uncoded  = request.path == "/uncoded",
	}
}

h3_coding_exchange :: proc(client: ^H3_Test_Client, endpoint: net.Endpoint, target: string, fields: []http3.Field) {
	client^ = {}
	client.endpoint = endpoint
	client.timeout = 5 * time.Second
	client.request.target = target
	client.request.headers = fields
	h3_test_client_start(client)
	h3_test_client_join(client)
}

h3_coding_header :: proc(result: ^http3.Client_Result, name: string) -> (string, bool) {
	for index in 0 ..< result.header_count {
		field, valid := http3.client_result_header(result, index)
		if valid && field.name == name {
			return field.value, true
		}
	}
	return "", false
}

@(test)
http3_dynamic_body_is_gzip_coded_off_the_listener :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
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
	testing.expect(t, len(plain) == H3_CODING_PLAIN)
	client := new(H3_Test_Client)
	defer free(client)
	gzip_fields := [1]http3.Field{{name = "accept-encoding", value = "gzip"}}

	h3_coding_exchange(client, endpoint, "/text", gzip_fields[:])
	coded := &client.result
	testing.expect(t, coded.error == .None, h3_test_error(coded))
	testing.expect_value(t, coded.status, 200)
	payload := coded.body[:coded.body_len]
	testing.expect(t, len(payload) > 0 && len(payload) < len(plain))
	encoding, encoded := h3_coding_header(coded, "content-encoding")
	testing.expect(t, encoded && encoding == "gzip")
	length, has_length := h3_coding_header(coded, "content-length")
	testing.expect(t, has_length && length == fmt.tprintf("%d", len(payload)))
	coding_decode(t, payload, plain)

	h3_coding_exchange(client, endpoint, "/text", nil)
	plain_result := &client.result
	testing.expect(t, plain_result.error == .None, h3_test_error(plain_result))
	testing.expect_value(t, plain_result.status, 200)
	testing.expect_value(t, h3_test_body(plain_result), string(plain))
	_, identity_coded := h3_coding_header(plain_result, "content-encoding")
	testing.expect(t, !identity_coded)
	identity_length, identity_has_length := h3_coding_header(plain_result, "content-length")
	testing.expect(t, identity_has_length && identity_length == fmt.tprintf("%d", H3_CODING_PLAIN))

	h3_coding_exchange(client, endpoint, "/uncoded", gzip_fields[:])
	untouched := &client.result
	testing.expect(t, untouched.error == .None, h3_test_error(untouched))
	testing.expect_value(t, untouched.status, 200)
	testing.expect_value(t, h3_test_body(untouched), string(plain))
	_, uncoded_coded := h3_coding_header(untouched, "content-encoding")
	testing.expect(t, !uncoded_coded)
	uncoded_length, uncoded_has_length := h3_coding_header(untouched, "content-length")
	testing.expect(t, uncoded_has_length && uncoded_length == fmt.tprintf("%d", H3_CODING_PLAIN))
}