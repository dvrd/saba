package saba_auth
import core "shared:auth/core"
import mapping "shared:auth/http"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import db "shared:kakunou"
clock :: proc(_: rawptr) -> i64 {
	return 1_700_000_000
}
@(test)
all_twenty_seven_routes_match_without_server_dependencies :: proc(t: ^testing.T) {
	testing.expect_value(t, len(mapping.ROUTES), 27)

	for expected in mapping.ROUTES {
		path := expected.pattern

		if strings.contains(path, ":id") {
			path, _ = strings.replace_all(path, ":id", "123", context.temp_allocator)
		}

		if strings.contains(path, ":provider") {
			path, _ = strings.replace_all(path, ":provider", "github", context.temp_allocator)
		}

		route, found := mapping.match(expected.method, path)
		testing.expect(t, found && route.id == expected.id && route.pattern == expected.pattern)
	}

	_, found := mapping.match("POST", "/api/v1/not-a-route")
	testing.expect(t, !found)
}
@(test)
malformed_json_is_charged_before_parsing_and_only_once :: proc(t: ^testing.T) {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	defer db.close(database); assert(init_schema(database).kind == .None)
	config := core.Config {
		public_origin = "https://app.example.test",
	}; service := core.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
	}
	assert(core.service_init(&service))

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	now := time.tick_now()

	for index in 0 ..< 31 {
		request := mapping.Request {
			allocator          = allocator,
			method             = "POST",
			path               = "/api/v1/accounts",
			headers            = {{"Content-Type", "application/json"}},
			body               = transmute([]u8)string("{"),
			has_content_length = true,
		}

		response := mapping.handle(
			&service,
			{allocator = allocator, peer_identity = "peer", now_unix = clock(nil), now_tick = now},
			&request,
		)
		testing.expect_value(t, response.status, .Bad_Request if index < 30 else .Too_Many_Requests)
	}
}
@(test)
json_and_form_media_policies_are_preserved :: proc(t: ^testing.T) {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	defer db.close(database); assert(init_schema(database).kind == .None)
	config := core.Config {
		public_origin = "https://app.example.test",
	}; service := core.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
	}
	assert(core.service_init(&service))

	allocator := context.temp_allocator
	call := core.Call {
		allocator     = allocator,
		peer_identity = "peer",
		now_unix      = clock(nil),
		now_tick      = time.tick_now(),
	}

	request := mapping.Request {
		allocator          = allocator,
		method             = "POST",
		path               = "/api/v1/accounts",
		headers            = {{"Content-Type", "text/plain"}},
		has_content_length = true,
	}

	testing.expect_value(t, mapping.handle(&service, call, &request).status, .Unsupported_Media_Type)
	request.headers = {{"Content-Type", "application/json"}}
	request.has_content_length = false
	testing.expect_value(t, mapping.handle(&service, call, &request).status, .Length_Required)
	request.path = "/api/v1/oauth/token"
	request.has_content_length = true
	testing.expect_value(t, mapping.handle(&service, call, &request).status, .Bad_Request)
	params, _, ok := mapping.parse_params("code=one&code=two", allocator)
	_ = params
	testing.expect(t, !ok)
}

@(test)
authorize_validation_distinguishes_missing_parameters_from_unsupported_response :: proc(t: ^testing.T) {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	defer db.close(database); assert(init_schema(database).kind == .None)
	config := core.Config {
		public_origin  = "https://app.example.test",
		client_id      = "client",
		redirect_count = 1,
	}

	config.redirect_uris[0] = "https://client.example/callback"
	config.providers[.Google] = {
		client_id     = "upstream",
		client_secret = "fixture",
	}

	service := core.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
		http = {exchange = proc(_: rawptr, _: core.HTTP_Request, _: mem.Allocator) -> (int, []u8, bool) {
				assert(false, "invalid authorize input must not call provider")
				return 0, nil, false
			}},
	}
	assert(core.service_init(&service))

	allocator := context.temp_allocator
	call := core.Call {
		allocator     = allocator,
		peer_identity = "peer",
		now_unix      = clock(nil),
		now_tick      = time.tick_now(),
	}

	request := mapping.Request {
		allocator = allocator,
		method    = "GET",
		path      = "/api/v1/oauth/authorize",
	}

	response := mapping.handle(&service, call, &request)
	testing.expect(t, response.status == .Bad_Request && strings.contains(string(response.body), "invalid_request"))
	request.query = "response_type=token"
	response = mapping.handle(&service, call, &request)
	testing.expect(
		t,
		response.status == .Bad_Request && strings.contains(string(response.body), "unsupported_response_type"),
	)
}
