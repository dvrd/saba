package saba_core

import async "shared:async"
import "core:net"
import http3 "shared:async/http/v3"
import "core:testing"
import "core:thread"
import "core:time"

H3_Fields_Server :: struct {
	config:  Server,
	control: Server_Control,
	ok:      bool,
}

h3_fields_empty_stream_next :: proc(_: rawptr, _: ^Stream_IO) -> Stream_Step {
	return .Done
}

// Writes "hop-stream" once, then ends. data points at a bool in the request heap.
h3_fields_hop_stream_next :: proc(data: rawptr, io: ^Stream_IO) -> Stream_Step {
	sent := cast(^bool)data
	if sent^ {
		return .Done
	}
	sent^ = true
	chunk, error := async.owned_copy_bounded(transmute([]u8)string("hop-stream"), 10, io.backing_allocator)
	if error != nil {
		return .Failed
	}
	if stream_submit(io, &chunk) != .Accepted {
		async.owned_destroy(&chunk)
		return .Failed
	}
	return .Chunk
}

h3_fields_handler :: proc(_: rawptr, _: ^Connection, request: ^Request) -> Response {
	switch request.path {
	case "/hop":
		headers := make([]Header, 5, request.allocator)
		headers[0] = {"Connection", "close"}
		headers[1] = {"Keep-Alive", "timeout=5"}
		headers[2] = {"Transfer-Encoding", "chunked"}
		headers[3] = {"Upgrade", "h2c"}
		headers[4] = {"X-Kept", "yes"}
		return {status = .OK, headers = headers, body = transmute([]u8)string("hop-filtered")}
	case "/hop-stream":
		headers := make([]Header, 5, request.allocator)
		headers[0] = {"Connection", "close"}
		headers[1] = {"Keep-Alive", "timeout=5"}
		headers[2] = {"Transfer-Encoding", "chunked"}
		headers[3] = {"Upgrade", "h2c"}
		headers[4] = {"X-Kept", "yes"}
		return {
			status = .OK,
			headers = headers,
			stream = {data = new(bool, request.allocator), next = h3_fields_hop_stream_next, content_length = 10},
		}
	case "/flood":
		headers := make([]Header, 80, request.allocator)
		for &header in headers {
			header = {"x-filler", "value"}
		}
		return {status = .OK, headers = headers, body = transmute([]u8)string("flood")}
	case "/split":
		headers := make([]Header, 1, request.allocator)
		headers[0] = {"x-note", "one\r\ntwo"}
		return {status = .OK, headers = headers, body = transmute([]u8)string("split")}
	case "/length":
		headers := make([]Header, 1, request.allocator)
		headers[0] = {"Content-Length", "1"}
		return {status = .OK, headers = headers, body = transmute([]u8)string("plain")}
	case "/unknown-length":
		return {status = .OK, stream = {next = h3_fields_empty_stream_next, content_length = -1}}
	}
	return {status = .OK, body = transmute([]u8)string("plain")}
}

// The wire layer treats an invalid response field section as a connection
// error. Connection-specific handler headers used to reach it unfiltered, so
// one `Connection: close` tore down every stream on the client's connection.
@(test)
http3_connection_specific_and_unrepresentable_response_headers_stay_stream_local :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	testing.expect(t, http3_skip_response_header("connection"))
	testing.expect(t, http3_skip_response_header("transfer-encoding"))
	testing.expect(t, http3_skip_response_header(":status"))
	testing.expect(t, http3_skip_response_header("content-length"))
	testing.expect(t, http3_field_valid("x-ok", "fine value"))
	testing.expect(t, !http3_field_valid("x bad", "v"))
	testing.expect(t, !http3_field_valid("x-ok", "a\nb"))
	testing.expect(t, !http3_field_valid("x-ok", " padded "))
	testing.expect(t, !http3_field_valid("", "v"))

	certificate := #load("../../tests/fixtures/tls/localhost.pem")
	store, created := async.certificate_from_pem(certificate, #load("../../tests/fixtures/tls/rsa2048.pem"), context.allocator)
	assert(created == nil)
	defer async.certificate_destroy(store)
	store_slot := [1]^async.Certificate{store}
	roots: async.Cert_Pool
	added, failure := async.cert_pool_parse(&roots, certificate)
	assert(added && failure == nil)
	defer async.cert_pool_destroy(&roots)
	fixture: H3_Fields_Server
	fixture.config = {
		handler = h3_fields_handler,
		control = &fixture.control,
		workers = 1,
		http3 = {enabled = true, endpoint = {net.IP4_Loopback, 0}, certificates = store_slot[:]},
	}
	worker := thread.create_and_start_with_poly_data(&fixture, proc(f: ^H3_Fields_Server) {f.ok = serve(f.config)})
	assert(worker != nil)
	defer {
		stop_server(&fixture.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, fixture.ok)
	}
	// A startup bound only: generous, since a loaded machine can take seconds
	// to start serve, and nothing here measures it.
	until := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server_ready(&fixture.control) && time.tick_diff(time.tick_now(), until) > 0 {
		thread.yield()
	}
	endpoint, ready := server_http3_endpoint(&fixture.control)
	if !testing.expect(t, ready && endpoint.port > 0) {
		return
	}

	exchange :: proc(endpoint: net.Endpoint, roots: ^async.Cert_Pool, path: string) -> http3.Client_Result {
		result: http3.Client_Result
		http3.client_exchange_request(
			&result,
			endpoint,
			"127.0.0.1",
			{method = "GET", target = path, authority = "127.0.0.1"},
			roots.roots[:roots.count],
			time.time_add(time.now(), 5 * time.Second),
		)

		return result
	}

	hop := exchange(endpoint, &roots, "/hop")
	testing.expect(t, hop.error == .None, h3_test_error(&hop))
	testing.expect_value(t, hop.status, .OK)
	testing.expect_value(t, h3_test_body(&hop), "hop-filtered")
	// Only x-kept survives beside whatever the transport adds itself.
	testing.expect(t, hop.header_count >= 1 && hop.header_count <= 3)

	// A streamed response drops the same fields its buffered form drops.
	hop_stream := exchange(endpoint, &roots, "/hop-stream")
	testing.expect(t, hop_stream.error == .None, h3_test_error(&hop_stream))
	testing.expect_value(t, hop_stream.status, .OK)
	testing.expect_value(t, h3_test_body(&hop_stream), "hop-stream")

	length := exchange(endpoint, &roots, "/length")
	testing.expect(t, length.error == .None, h3_test_error(&length))
	testing.expect_value(t, h3_test_body(&length), "plain")
	found_length := false
	for i in 0 ..< length.header_count {
		field, valid := http3.client_result_header(&length, i)
		if !valid {
			continue
		}
		if field.name == "content-length" {
			found_length = true
			testing.expect_value(t, field.value, "5")
		}
	}
	testing.expect(t, found_length)

	unknown_length := exchange(endpoint, &roots, "/unknown-length")
	testing.expect(t, unknown_length.error == .None, h3_test_error(&unknown_length))
	for i in 0 ..< unknown_length.header_count {
		field, valid := http3.client_result_header(&unknown_length, i)
		if !valid {
			continue
		}
		testing.expect(t, field.name != "content-length")
	}

	flood := exchange(endpoint, &roots, "/flood")
	testing.expect(t, flood.error == .None, h3_test_error(&flood))
	testing.expect_value(t, flood.status, .Internal_Server_Error)

	split := exchange(endpoint, &roots, "/split")
	testing.expect(t, split.error == .None, h3_test_error(&split))
	testing.expect_value(t, split.status, .Internal_Server_Error)
}
