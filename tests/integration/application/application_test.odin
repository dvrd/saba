package saba_application

import core "../core"
import development "../development"
import modules_api "../modules"
import "core:mem"
import "core:log"
import "core:strings"
import "core:testing"

@(test)
application_preserves_core_handler_state_and_routes :: proc(t: ^testing.T) {
	calls := 0
	state := State {
		config = {
			server = {
				handler_data = &calls,
				handler = proc(data: rawptr, _: ^core.Connection, r: ^core.Request) -> core.Response {
					(cast(^int)data)^ += 1
					assert(core.match_route(r, "POST", "/items/:id"))
					assert(core.path_value(r, "id") == "42")
					return {status = .Accepted, body = r.body}
				},
			},
		},
	}

	request := core.Request {
		method = "POST",
		path   = "/items/42",
		body   = []u8{'o', 'k'},
	}

	connection: core.Connection
	response := handle_request(&state, &connection, &request)
	testing.expect_value(t, calls, 1)
	testing.expect_value(t, response.status, .Accepted)
	testing.expect_value(t, string(response.body), "ok")
}

@(test)
application_builtin_priority_and_development_injection :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	state := State {
		config = {
			development = true,
			server = {handler = proc(_: rawptr, _: ^core.Connection, r: ^core.Request) -> core.Response {
					return core.make_response(
						r,
						.OK,
						{{"Content-Type", "text/html"}},
						transmute([]u8)string("<head></head>"),
					)
				}},
		},
	}

	request := core.Request {
		method    = "GET",
		path      = "/plain",
		allocator = allocator,
	}

	connection: core.Connection
	response := handle_request(&state, &connection, &request)
	testing.expect(t, strings.contains(string(response.body), development.RELOAD_CLIENT_TAG))
	// The framework's modules are build input; Saba owns their path but serves
	// nothing there.
	request.path = modules_api.JSX_RUNTIME_URL
	runtime_response, matched := builtin_response(&state, &request)
	testing.expect(t, matched)
	testing.expect_value(t, runtime_response.status, .Not_Found)
}

// A coded body cannot be edited, so development serves it as the handler wrote it.
@(test)
application_leaves_coded_html_alone_in_development :: proc(t: ^testing.T) {
	state := State {
		config = {
			development = true,
			server = {handler = proc(_: rawptr, _: ^core.Connection, r: ^core.Request) -> core.Response {
					return core.make_response(
						r,
						.OK,
						{{"Content-Type", "text/html"}, {"Content-Encoding", "gzip"}},
						transmute([]u8)string("\x1f\x8b\x08\x00"),
					)
				}},
		},
	}
	request := core.Request {
		method    = "GET",
		path      = "/coded",
		allocator = context.temp_allocator,
	}
	connection: core.Connection
	response := handle_request(&state, &connection, &request)
	testing.expect_value(t, response.status, .OK)
	testing.expect_value(t, len(response.body), 4)
	testing.expect(t, len(response.body) == 4 && response.body[0] == 0x1f && response.body[1] == 0x8b && response.body[2] == 0x08 && response.body[3] == 0x00)
}

// A streamed page produces its bytes later. Its body is not the document, so
// the reload client is not spliced into it.
@(test)
application_leaves_streamed_html_alone_in_development :: proc(t: ^testing.T) {
	state := State {
		config = {
			development = true,
			server = {handler = proc(_: rawptr, _: ^core.Connection, r: ^core.Request) -> core.Response {
					response := core.make_response(
						r,
						.OK,
						{{"Content-Type", "text/html"}},
						transmute([]u8)string("<head></head>"),
					)
					response.stream.content_length = -1
					return response
				}},
		},
	}
	request := core.Request {
		method    = "GET",
		path      = "/streamed",
		allocator = context.temp_allocator,
	}
	connection: core.Connection
	response := handle_request(&state, &connection, &request)
	testing.expect_value(t, string(response.body), "<head></head>")
}
