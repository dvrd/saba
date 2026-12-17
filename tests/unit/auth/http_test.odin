package saba_auth
import auth "shared:auth/core"
import auth_http "shared:auth/http"
import "shared:async"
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
	testing.expect_value(t, len(auth_http.ROUTES), 27)

	for expected in auth_http.ROUTES {
		path := expected.pattern

		if strings.contains(path, ":id") {
			path, _ = strings.replace_all(path, ":id", "123", context.temp_allocator)
		}

		if strings.contains(path, ":provider") {
			path, _ = strings.replace_all(path, ":provider", "github", context.temp_allocator)
		}

		route, found := auth_http.match(expected.method, path)
		testing.expect(t, found && route.id == expected.id && route.pattern == expected.pattern)
	}

	_, found := auth_http.match(.POST, "/api/v1/not-a-route")
	testing.expect(t, !found)
}
@(test)
malformed_json_is_charged_before_parsing_and_only_once :: proc(t: ^testing.T) {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	defer db.close(database); assert(init_schema(database).kind == .None)
	config := auth.Config {
		public_origin = "https://app.example.test",
	}; service := auth.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
	}
	assert(auth.service_init(&service))

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	now := time.tick_now()

	for index in 0 ..< 31 {
		request := async.HTTP_Received_Request {
			method             = .POST,
			path               = "/api/v1/accounts",
			headers            = {{"Content-Type", "application/json"}},
			body               = transmute([]u8)string("{"),
		}

		response, _ := auth_http.handle(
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
	config := auth.Config {
		public_origin = "https://app.example.test",
	}; service := auth.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
	}
	assert(auth.service_init(&service))

	allocator := context.temp_allocator
	call := auth.Call {
		allocator     = allocator,
		peer_identity = "peer",
		now_unix      = clock(nil),
		now_tick      = time.tick_now(),
	}

	request := async.HTTP_Received_Request {
		method             = .POST,
		path               = "/api/v1/accounts",
		headers            = {{"Content-Type", "text/plain"}},
	}

	response, _ := auth_http.handle(&service, call, &request)
	testing.expect_value(t, response.status, .Unsupported_Media_Type)
	request.headers = {{"Content-Type", "application/json"}}
	response, _ = auth_http.handle(&service, call, &request)
	testing.expect_value(t, response.status, .Length_Required)
	// HTTP/2 and HTTP/3 need not announce the body they send.
	request.body = transmute([]u8)string("{")
	response, _ = auth_http.handle(&service, call, &request)
	testing.expect_value(t, response.status, .Bad_Request)
	request.body = nil
	request.headers = {{"Content-Type", "application/json"}, {"Content-Length", "0"}}
	request.path = "/api/v1/oauth/token"
	response, _ = auth_http.handle(&service, call, &request)
	testing.expect_value(t, response.status, .Bad_Request)
	params, _, ok := auth_http.parse_params("code=one&code=two", allocator)
	_ = params
	testing.expect(t, !ok)
}

@(test)
authorize_validation_distinguishes_missing_parameters_from_unsupported_response :: proc(t: ^testing.T) {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	defer db.close(database); assert(init_schema(database).kind == .None)
	config := auth.Config {
		public_origin  = "https://app.example.test",
		client_id      = "client",
		redirect_count = 1,
	}

	config.redirect_uris[0] = "https://client.example/callback"
	config.providers[.Google] = {
		client_id     = "upstream",
		client_secret = "fixture",
	}

	service := auth.Service {
		config = &config,
		store = store(database),
		clock = {now_unix = clock},
		http = {exchange = proc(_: rawptr, _: auth.HTTP_Request, _: mem.Allocator) -> (int, []u8, bool) {
				assert(false, "invalid authorize input must not call provider")
				return 0, nil, false
			}},
	}
	assert(auth.service_init(&service))

	allocator := context.temp_allocator
	call := auth.Call {
		allocator     = allocator,
		peer_identity = "peer",
		now_unix      = clock(nil),
		now_tick      = time.tick_now(),
	}

	request := async.HTTP_Received_Request {
		method    = .GET,
		path      = "/api/v1/oauth/authorize",
	}

	response, _ := auth_http.handle(&service, call, &request)
	testing.expect(t, response.status == .Bad_Request && strings.contains(string(response.body), "invalid_request"))
	request.query = "response_type=token"
	response, _ = auth_http.handle(&service, call, &request)
	testing.expect(
		t,
		response.status == .Bad_Request && strings.contains(string(response.body), "unsupported_response_type"),
	)
}
