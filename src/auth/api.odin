package saba_auth

import auth "shared:auth/core"
import auth_http "shared:auth/http"
import "core:time"
import core "../core"

system_clock :: proc() -> auth.Clock {
	return {now_unix = proc(_: rawptr) -> i64 {return time.to_unix_seconds(time.now())}}
}

// auth's HTTP API, served on Saba: the handler_data of api_handler. The service
// and everything it uses must outlive the requests.
API :: struct {
	service:        ^auth.Service,
	// Finds the client's address, which auth limits attempts by. Zero is the
	// address the connection came from.
	client_address: Client_Address_Resolver,
}

// Whether a request is for auth's API.
is_api_request :: proc(request: ^core.Request) -> bool {
	if request == nil {
		return false
	}

	_, ok := auth_http.match(request.method, request.path)

	return ok
}

// A core.Handler over an ^API. It blocks the worker for as long as auth works;
// offloaded_api_handler does not.
api_handler :: proc(data: rawptr, connection: ^core.Connection, request: ^core.Request) -> core.Response {
	return serve_api(cast(^API)data, connection, request)
}

serve_api :: proc(api: ^API, connection: ^core.Connection, request: ^core.Request) -> core.Response {
	if api == nil ||
	   api.service == nil ||
	   connection == nil ||
	   request == nil ||
	   api.service.clock.now_unix == nil {
		return {status = .Internal_Server_Error}
	}

	service := api.service
	address, status := resolve_client_address(connection, request, api.client_address, request.allocator)
	if status != .None {
		return {status = status}
	}
	call := auth.Call {
		allocator     = request.allocator,
		peer_identity = address,
		now_unix      = service.clock.now_unix(service.clock.data),
		now_tick      = time.tick_now(),
	}
	response, route := auth_http.handle(service, call, &request.http)
	if route.pattern != "" {
		request.route = route.pattern
	}
	return {http = response}
}
