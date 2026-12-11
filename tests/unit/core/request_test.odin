package saba_core

import "core:mem"
import "core:strings"
import "core:testing"

// A head of `size` bytes: one padded field, ending in the blank line.
request_head_of_size :: proc(size: int) -> []u8 {
	head := make([]u8, size)
	for &c in head {
		c = 'x'
	}
	copy(head, "GET / HTTP/1.1\r\nHost: example.com\r\nX: ")
	copy(head[size - 4:], "\r\n\r\n")

	return head
}

// The transport's head buffer stops growing at the limit, so a head that
// fills it exactly is the largest one a peer can send and must be served.
@(test)
request_head_of_exactly_the_limit_is_accepted :: proc(t: ^testing.T) {
	headers: [REQUEST_HEADER_COUNT_LIMIT]Header
	exact := request_head_of_size(REQUEST_HEADER_LIMIT)
	defer delete(exact)
	request, status := parse_request(string(exact), headers[:])
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, request.path, "/")

	over := request_head_of_size(REQUEST_HEADER_LIMIT + 1)
	defer delete(over)
	_, status = parse_request(string(over), headers[:])
	testing.expect_value(t, status, HTTP_Status.Request_Header_Fields_Too_Large)
}

// Media type matching ignores case, parameters and the spaces around them.
@(test)
json_media_type_ignores_parameters_and_surrounding_space :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	for sample in ([]struct {
			content_type: string,
			status:       HTTP_Status,
		} {
			{"application/json", .None},
			{"Application/JSON; charset=utf-8", .None},
			{"application/json ; charset=utf-8", .None},
			{"application/json-seq", .Unsupported_Media_Type},
			{"text/plain", .Unsupported_Media_Type},
			{"", .Unsupported_Media_Type},
		}) {
		request := Request {
			allocator          = mem.dynamic_arena_allocator(&arena),
			version            = "HTTP/1.1",
			has_content_length = true,
			headers            = {{"Content-Type", sample.content_type}},
			body               = transmute([]u8)string(`{"n":7}`),
		}
		value: struct {
			n: int,
		}
		testing.expectf(
			t,
			read_json(&request, &value) == sample.status,
			"Content-Type %q: want %v",
			sample.content_type,
			sample.status,
		)
	}
}

@(test)
absolute_form_publishes_one_authority_host :: proc(t: ^testing.T) {
	headers: [REQUEST_HEADER_COUNT_LIMIT]Header
	request, status := parse_request(
		"GET http://a.example/path HTTP/1.1\r\nHost: A.Example\r\nX-Test: kept\r\n\r\n",
		headers[:],
	)
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, header_value(&request, "Host"), "a.example")

	host_count := 0
	for header in request.headers {
		if strings.equal_fold(header.name, "Host") {
			host_count += 1
		}
	}
	testing.expect_value(t, host_count, 1)
}

@(test)
absolute_form_rejects_a_mismatched_host :: proc(t: ^testing.T) {
	headers: [REQUEST_HEADER_COUNT_LIMIT]Header
	_, status := parse_request(
		"GET http://a.example/path HTTP/1.1\r\nhOsT: b.example\r\n\r\n",
		headers[:],
	)
	testing.expect_value(t, status, HTTP_Status.Bad_Request)
}

@(test)
origin_form_preserves_its_host_header :: proc(t: ^testing.T) {
	headers: [REQUEST_HEADER_COUNT_LIMIT]Header
	request, status := parse_request(
		"GET /path HTTP/1.1\r\nHost: a.example\r\nX-Test: kept\r\n\r\n",
		headers[:],
	)
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, request.path, "/path")
	testing.expect_value(t, len(request.headers), 2)
	testing.expect_value(t, request.headers[0].name, "Host")
	testing.expect_value(t, request.headers[0].value, "a.example")
	testing.expect_value(t, request.headers[1].name, "X-Test")
	testing.expect_value(t, request.headers[1].value, "kept")
}

@(test)
absolute_form_without_host_publishes_its_authority :: proc(t: ^testing.T) {
	headers: [REQUEST_HEADER_COUNT_LIMIT]Header
	request, status := parse_request(
		"GET http://a.example/path HTTP/1.0\r\nX-Test: kept\r\n\r\n",
		headers[:],
	)
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, header_value(&request, "Host"), "a.example")
	testing.expect_value(t, len(request.headers), 2)
	testing.expect_value(t, request.headers[1].name, "Host")
	testing.expect_value(t, request.headers[1].value, "a.example")
}

// A last *name takes the rest of the path with its slashes; *name? may take
// none. Neither matches an empty segment, a trailing slash or a later segment.
@(test)
catch_all_routes_take_the_rest_of_the_path :: proc(t: ^testing.T) {
	Case :: struct {
		pattern, path, value: string,
		matches:             bool,
	}
	cases := []Case {
		{"/docs/*rest", "/docs/a", "a", true},
		{"/docs/*rest", "/docs/a/b/c", "a/b/c", true},
		{"/docs/*rest", "/docs", "", false},
		{"/docs/*rest", "/docs/", "", false},
		{"/docs/*rest", "/docs/a/", "", false},
		{"/docs/*rest", "/docs/a//b", "", false},
		{"/docs/*rest", "/other/a", "", false},
		{"/docs/*rest?", "/docs", "", true},
		{"/docs/*rest?", "/docs/a/b", "a/b", true},
		{"/*rest?", "/", "", true},
		{"/*rest", "/", "", false},
		{"/*rest", "/x/y", "x/y", true},
		{"/:team/*rest", "/red/a/b", "a/b", true},
		{"/docs/*rest/edit", "/docs/a/edit", "", false},
		{"/docs/*", "/docs/a", "", false},
		{"/:rest/*rest", "/a/b", "", false},
	}
	for c in cases {
		request := Request {
			method = "GET",
			path   = c.path,
		}
		matched := match_route(&request, "GET", c.pattern)
		testing.expectf(t, matched == c.matches, "%s against %s: matched %v", c.pattern, c.path, matched)
		if matched {
			testing.expectf(t, path_value(&request, "rest") == c.value, "%s against %s: rest %q", c.pattern, c.path, path_value(&request, "rest"))
		} else {
			testing.expect_value(t, request.path_parameter_count, 0)
		}
	}
	request := Request {
		method = "GET",
		path   = "/red/a/b",
	}
	if testing.expect(t, match_route(&request, "GET", "/:team/*rest")) {
		testing.expect_value(t, path_value(&request, "team"), "red")
	}
}
