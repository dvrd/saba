package saba_auth

import auth "shared:auth/core"
import auth_http "shared:auth/http"
import rt "base:runtime"
import "core:mem"
import "core:strings"
import "core:time"
import "shared:async"
import core "../core"
import offload "../offload"

// auth's HTTP API with its blocking work on offload lanes: the handler_data of
// offloaded_api_handler. The service and lanes must outlive every request,
// including one still running after its client left.
// Ports/allocators must be safe for concurrent calls. Configure distinct bounded
// lanes to keep provider latency and password work from consuming all DB slots.
// A use case runs once on its selected lane, including its synchronous store,
// mail and HTTP calls. Cancellation is not transaction rollback or replay.
Offloaded_API :: struct {
	service:        ^auth.Service,
	// The threads each route's work runs on: password hashing, calls to the
	// sign-in providers, and everything else.
	password_lane:  ^async.Offload_Pool,
	provider_lane:  ^async.Offload_Pool,
	database_lane:  ^async.Offload_Pool,
	client_address: Client_Address_Resolver,
	timeout:        time.Duration,
}
@(private)
Offloaded_Request :: struct {
	arena:          mem.Dynamic_Arena,
	allocator:      mem.Allocator,
	binding:        async.Budget_Binding,
	service:        ^auth.Service,
	request:        async.HTTP_Received_Request,
	client_address: string,
	cancellation:   core.Request_Context,
	response:       async.HTTP_Response,
}

offloaded_api_handler :: proc(data: rawptr, connection: ^core.Connection, request: ^core.Request) -> core.Response {
	api := cast(^Offloaded_API)data

	if api == nil || api.service == nil || request == nil || api.service.clock.now_unix == nil {
		return {status = .Internal_Server_Error}
	}

	route, matched := auth_http.match(request.method, request.path)
	if !matched {
		return {status = .Not_Found}
	}
	request.route = route.pattern
	lane := route_lane(api, route.id)
	if lane == nil {
		return {status = .Service_Unavailable}
	}
	offloaded := offloaded_request_new(api.service, request.resources)
	if offloaded == nil {
		return allocation_failure(request)
	}
	allocator := mem.dynamic_arena_allocator(&offloaded.arena)
	client_address, status := resolve_client_address(connection, request, api.client_address, allocator)

	if status != .None {
		offloaded_request_drop(offloaded)
		return {status = status}
	}

	offloaded.client_address = client_address

	if !offloaded_request_copy(offloaded, request) {
		offloaded_request_drop(offloaded)
		return allocation_failure(request)
	}

	work := async.Offload_Work{data = offloaded, run = offloaded_request_run, drop = offloaded_request_drop}
	response, ok := offload.response(lane, &work, offloaded_request_response, api.timeout)

	if !ok {
		offloaded_request_drop(offloaded)
		return allocation_failure(request)
	}

	return response
}

@(private)
route_lane :: proc(api: ^Offloaded_API, route: auth_http.Route_ID) -> ^async.Offload_Pool {
	#partial switch route {
	case .handle_authorize, .handle_callback, .handle_token, .handle_link, .handle_email_request:
		return api.provider_lane
	case .handle_create_account,
	     .handle_create_session,
	     .handle_password_change,
	     .handle_email_change,
	     .handle_account_delete,
	     .handle_identity_unlink,
	     .handle_email_redeem:
		return api.password_lane
	}

	return api.database_lane
}

@(private)
offloaded_request_new :: proc(service: ^auth.Service, scope: async.Budget_Scope) -> ^Offloaded_Request {
	allocator := rt.heap_allocator()
	binding: async.Budget_Binding

	if async.budget_managed(scope) {
		owner, error := async.budget_binding_create(scope)
		if error != nil {
			return nil
		}
		binding = owner
		allocator = async.budget_allocator(owner)
	}

	offloaded, error := new(Offloaded_Request, allocator)

	if error != nil || offloaded == nil {
		async.budget_binding_release(&binding)
		return nil
	}

	offloaded.service, offloaded.allocator, offloaded.binding = service, allocator, binding
	mem.dynamic_arena_init(
		&offloaded.arena,
		block_allocator = allocator,
		array_allocator = allocator,
		block_size = 16 * mem.Kilobyte,
		out_band_size = 8 * mem.Kilobyte,
	)

	return offloaded
}

@(private)
allocation_failure :: proc(request: ^core.Request) -> core.Response {
	if async.budget_managed(request.resources) {
		return {status = .Service_Unavailable, close_connection = true}
	}

	return {status = .Internal_Server_Error}
}

@(private)
clone_headers :: proc(source: []core.Header, allocator: mem.Allocator) -> ([]core.Header, bool) {
	headers, error := make([]core.Header, len(source), allocator)

	if error != nil {
		return nil, false
	}

	for field, i in source {
		name, name_error := strings.clone(field.name, allocator)
		value, value_error := strings.clone(field.value, allocator)

		if name_error != nil || value_error != nil {
			return nil, false
		}

		headers[i] = {name, value}
	}

	return headers, true
}

@(private)
offloaded_request_copy :: proc(offloaded: ^Offloaded_Request, request: ^core.Request) -> bool {
	allocator := mem.dynamic_arena_allocator(&offloaded.arena)
	method_text, e1 := strings.clone(request.method_text, allocator)
	path, e2 := strings.clone(request.path, allocator)
	query, e3 := strings.clone(request.query, allocator)
	body, e4 := make([]u8, len(request.body), allocator)

	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
		return false
	}

	headers, headers_ok := clone_headers(request.headers, allocator)

	if !headers_ok {
		return false
	}

	copy(body, request.body)
	offloaded.request = {
		method      = request.method,
		method_text = method_text,
		path        = path,
		query       = query,
		headers     = headers,
		body        = body,
	}
	retained, ok := core.retain_request_context(request.cancellation)
	if !ok {
		return false
	}
	offloaded.cancellation = retained

	return true
}

@(private)
offloaded_request_run :: proc(data: rawptr, ctx: async.Offload_Work_Context) -> bool {
	offloaded := cast(^Offloaded_Request)data
	if async.offload_cancelled(ctx) || core.request_cancelled(offloaded.cancellation) {
		return false
	}
	call := auth.Call {
		allocator     = mem.dynamic_arena_allocator(&offloaded.arena),
		peer_identity = offloaded.client_address,
		now_unix      = offloaded.service.clock.now_unix(offloaded.service.clock.data),
		now_tick      = time.tick_now(),
	}

	offloaded.response, _ = auth_http.handle(offloaded.service, call, &offloaded.request)

	return true
}

@(private)
offloaded_request_response :: proc(data: rawptr, allocator: mem.Allocator) -> (core.Response, bool) {
	offloaded := cast(^Offloaded_Request)data
	body, error := make([]u8, len(offloaded.response.body), allocator)

	if error != nil {
		return {}, false
	}

	headers, headers_ok := clone_headers(offloaded.response.headers, allocator)

	if !headers_ok {
		return {}, false
	}

	copy(body, offloaded.response.body)

	return {status = offloaded.response.status, headers = headers, body = body}, true
}

@(private)
offloaded_request_drop :: proc(data: rawptr) {
	offloaded := cast(^Offloaded_Request)data
	allocator, binding := offloaded.allocator, offloaded.binding
	offloaded.binding = {}
	core.release_request_context(&offloaded.cancellation)
	mem.dynamic_arena_destroy(&offloaded.arena)
	free(offloaded, allocator)
	async.budget_binding_release(&binding)
}
