package saba_core

import async "shared:async"
import "core:strings"
import "core:testing"
import h2 "shared:async/http/v2"

@(test)
h2_limits_match_exchange_budgets :: proc(t: ^testing.T) {
	one := h2_make_limits(1)
	testing.expect_value(t, one.streams, 1)
	testing.expect_value(t, one.reserved_streams, 0)
	testing.expect_value(t, one.frame_payload_bytes, H2_FRAME_BYTES)
	testing.expect_value(t, one.header_block_bytes, REQUEST_HEADER_LIMIT)
	testing.expect_value(t, one.header_list_bytes, REQUEST_HEADER_LIMIT)
	testing.expect_value(t, one.header_fields, REQUEST_HEADER_COUNT_LIMIT)
	testing.expect_value(t, one.hpack_table_bytes, 4096)
	testing.expect_value(t, one.retained_body_bytes, H2_BODY_BUFFER)
	testing.expect_value(t, one.body_chunks, H2_BODY_CHUNKS)
	testing.expect(t, h2.limits_validate(one) == nil)
	zero := h2_make_limits(0)
	testing.expect_value(t, zero.streams, 0)
	testing.expect(t, h2.limits_validate(zero) == nil)
}

@(test)
h2_concurrency_policy_is_explicit_and_resource_bounded :: proc(t: ^testing.T) {
	testing.expect(t, http2_config_valid({}) && http2_config_valid({max_concurrent_streams = 256}))
	testing.expect(t, !http2_config_valid({max_concurrent_streams = -1}))
	testing.expect(t, !http2_config_valid({max_concurrent_streams = 257}))
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	testing.expect_value(t, h2_stream_allowance(&fixture.task), 32)
	fixture.runtime.config.http2.max_concurrent_streams = 12
	testing.expect_value(t, h2_stream_allowance(&fixture.task), 12)
	fixture.runtime.config.http2.max_concurrent_streams = 256
	testing.expect_value(t, h2_stream_allowance(&fixture.task), 64)
}

@(test)
h2_zero_stream_budget_advertises_zero_without_fallback :: proc(t: ^testing.T) {
	limits := DEFAULT_CONNECTION_RESOURCES
	limits.streams = 0
	fixture: Resource_Test
	resource_test_init(&fixture, {connection_limits = limits})
	defer resource_test_finish(&fixture)
	testing.expect_value(t, h2_stream_allowance(&fixture.task), 0)
	assert(h2_begin(&fixture.task))
	defer h2_destroy(&fixture.task)
	controls, valid := h2.connection_control_stats(&fixture.task.http2.engine)
	grant, present := controls.advertised.max_concurrent_streams.?
	testing.expect(t, valid && present && grant == 0)
	testing.expect(t, len(fixture.task.http2.requests) == 0 && len(fixture.task.http2.upgrades) == 0)
}

// The engine refuses a body that is not the declared length, and a field
// section over the limit Saba gives it, before Saba sees either. Saba checks
// both again where it hands the request to the handler. No peer can reach
// those checks through the engine, so these call them directly.
@(test)
h2_body_shorter_than_declared_never_reaches_the_handler :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	called := false
	fixture.runtime.config.handler = proc(data: rawptr, _: ^Connection, _: ^Request) -> Response {
		(cast(^bool)data)^ = true
		return {}
	}
	fixture.runtime.config.handler_data = &called

	request := new(H2_Request)
	defer free(request)
	request.request_open, request.have_length = true, true
	request.expected, request.body_len = 10, 5
	fixture.task.http2_request = request
	h2_request_complete(&fixture.task)
	testing.expect(t, request.failed, "a body shorter than its content-length was accepted")
	testing.expect(t, !called, "the handler saw a body shorter than its content-length")
}

@(test)
h2_request_over_the_field_limit_is_refused_before_the_handler :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	request := new(H2_Request)
	defer free(request)
	fixture.task.http2_request = request

	// With the Host field Saba adds from :authority, one field over the limit.
	fields := make([]async.Hpack_Field, REQUEST_HEADER_COUNT_LIMIT)
	defer delete(fields)
	for &field in fields {
		field = {
			name  = "x-filler",
			value = "v",
		}
	}
	summary := h2.Header_Summary {
		fields            = fields,
		method            = "GET",
		scheme            = "https",
		authority         = "localhost",
		path              = "/",
		authority_present = true,
	}
	testing.expect(t, !h2_request_decode(&fixture.task, summary, false), "a request over the field limit was decoded")
	testing.expect(t, !request.failed, "an oversized field section is the peer's error, not a failure of the stream's storage")

	// At the limit the request is decoded. Its body is still open, so nothing
	// is dispatched; the fixture's own request is put back for its cleanup.
	saved := fixture.task.request
	summary.fields = fields[:REQUEST_HEADER_COUNT_LIMIT - 1]
	if testing.expect(t, h2_request_decode(&fixture.task, summary, false), "a request at the field limit was refused") {
		testing.expect_value(t, len(fixture.task.request.headers), REQUEST_HEADER_COUNT_LIMIT)
	}
	fixture.task.request = saved
}

// HPACK lets a client split one Cookie field into a field per crumb. The
// handler sees them joined with "; " as one cookie header, as over HTTP/1.1
// (RFC 9113 section 8.2.3); empty crumbs are no cookie-pairs and drop out.
@(test)
h2_cookie_crumbs_reach_the_handler_as_one_header :: proc(t: ^testing.T) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	request := new(H2_Request)
	defer free(request)
	fixture.task.http2_request = request
	saved := fixture.task.request

	fields := []async.Hpack_Field{{name = "cookie", value = "a=1"}, {name = "accept", value = "*/*"}, {name = "cookie", value = ""}, {name = "cookie", value = "b=2"}}
	summary := h2.Header_Summary {
		fields            = fields,
		method            = "GET",
		scheme            = "https",
		authority         = "localhost",
		path              = "/",
		authority_present = true,
	}
	if testing.expect(t, h2_request_decode(&fixture.task, summary, false), "the request was refused") {
		cookies := 0
		value := ""
		for header in fixture.task.request.headers {
			if header.name == "cookie" {
				cookies += 1
				value = header.value
			}
		}
		testing.expect_value(t, cookies, 1)
		testing.expect_value(t, value, "a=1; b=2")
		testing.expect_value(t, len(fixture.task.request.headers), 3)
	}

	empty := []async.Hpack_Field{{name = "cookie", value = ""}}
	summary.fields = empty
	if testing.expect(t, h2_request_decode(&fixture.task, summary, false), "the request was refused") {
		for header in fixture.task.request.headers {
			testing.expect(t, header.name != "cookie", "a request of empty crumbs has no cookie header")
		}
	}
	fixture.task.request = saved
}

// The receive window is a setting with a default above the protocol's own.
// The engine advertises what it selects, for a stream from its first octet,
// and keeps a window of body storage whatever the stream allowance is.
@(test)
h2_receive_window_is_configured_and_advertised :: proc(t: ^testing.T) {
	testing.expect(t, http2_config_valid({receive_window_bytes = H2_MIN_RECEIVE_WINDOW}))
	testing.expect(t, http2_config_valid({receive_window_bytes = H2_MAX_RECEIVE_WINDOW}))
	testing.expect(t, !http2_config_valid({receive_window_bytes = H2_MIN_RECEIVE_WINDOW - 1}))
	testing.expect(t, !http2_config_valid({receive_window_bytes = H2_MAX_RECEIVE_WINDOW + 1}))
	testing.expect(t, !http2_config_valid({receive_window_bytes = -1}))
	testing.expect_value(t, h2_receive_window({}), H2_RECEIVE_WINDOW)
	testing.expect_value(t, h2_receive_window({receive_window_bytes = 300_000}), 300_000)

	for configured in ([]int{0, H2_MIN_RECEIVE_WINDOW, 300_000, 4 * 1024 * 1024}) {
		fixture: Resource_Test
		resource_test_init(&fixture)
		// One stream: nothing but the window asks for this much body storage.
		fixture.runtime.config.http2 = {
			max_concurrent_streams = 1,
			receive_window_bytes   = configured,
		}
		wanted := H2_RECEIVE_WINDOW if configured == 0 else configured
		if testing.expect(t, h2_begin(&fixture.task)) {
			session := fixture.task.http2
			testing.expect_value(t, h2.receive_window_effective(session.limits), i64(wanted))
			testing.expect(t, session.limits.retained_body_bytes >= wanted)
			testing.expect_value(t, h2.stream_receive_window_effective(session.limits), i64(wanted))
			testing.expect_value(t, h2.stream_receive_window_max_effective(session.limits), i64(wanted))
			controls, valid := h2.connection_control_stats(&session.engine)
			testing.expect(t, valid)
			testing.expect_value(t, int(controls.advertised.initial_window_size), wanted)
			h2_destroy(&fixture.task)
		}
		resource_test_finish(&fixture)
	}
}

// What the handler of one extended CONNECT was given.
H2_Upgrade_Headers :: struct {
	count:    int,
	hosts:    int,
	host:     [64]u8,
	host_len: int,
}

h2_upgrade_note_headers :: proc(data: rawptr, _: ^Connection, request: ^Request) -> Response {
	seen := cast(^H2_Upgrade_Headers)data
	seen.count = len(request.headers)
	for header in request.headers {
		if strings.equal_fold(header.name, "host") {
			seen.hosts += 1
			n := min(len(header.value), len(seen.host))
			copy(seen.host[:n], header.value)
			seen.host_len = n
		}
	}
	return {}
}

h2_open_upgrade :: proc(t: ^testing.T, authority: string, fields: []async.Hpack_Field, seen: ^H2_Upgrade_Headers) {
	fixture: Resource_Test
	resource_test_init(&fixture)
	defer resource_test_finish(&fixture)
	upgrades: [1]^H2_Upgrade
	session := HTTP2_Session {
		allocator = context.allocator,
		upgrades  = upgrades[:],
	}
	fixture.task.http2 = &session
	fixture.runtime.config.handler = h2_upgrade_note_headers
	fixture.runtime.config.handler_data = seen
	opened := h2_upgrade_open(
		&fixture.task,
		h2.Headers_Event {
			summary = {
				fields            = fields,
				method            = "CONNECT",
				scheme            = "https",
				authority         = authority,
				path              = "/chat",
				protocol          = "websocket",
				authority_present = true,
			},
		},
	)
	testing.expect(t, opened, "extended CONNECT was not opened")
	if upgrades[0] != nil {
		h2_upgrade_release(upgrades[0])
	}
}

// Extended CONNECT keeps one Host. A field list that already has host, equal
// to the authority, is not given another. A list with no host still gets one
// Host from the authority. A second Host is what the WebSocket handshake rejects.
@(test)
h2_extended_connect_keeps_one_host :: proc(t: ^testing.T) {
	authority := "example.test"
	present: H2_Upgrade_Headers
	present_fields := [2]async.Hpack_Field {
		{name = "host", value = authority},
		{name = "sec-websocket-version", value = "13"},
	}
	h2_open_upgrade(t, authority, present_fields[:], &present)
	testing.expect_value(t, present.hosts, 1)
	testing.expect_value(t, present.count, 2)
	testing.expect_value(t, string(present.host[:present.host_len]), authority)

	absent: H2_Upgrade_Headers
	absent_fields := [1]async.Hpack_Field {
		{name = "sec-websocket-version", value = "13"},
	}
	h2_open_upgrade(t, authority, absent_fields[:], &absent)
	testing.expect_value(t, absent.hosts, 1)
	testing.expect_value(t, absent.count, 2)
	testing.expect_value(t, string(absent.host[:absent.host_len]), authority)
}
