package saba_auth

import core "shared:auth/core"
import mapping "shared:auth/http"
import rt "base:runtime"
import "core:mem"
import "core:strings"
import "core:time"
import "shared:async"
import server "../core"
import adapter "../offload"

// Host-owned service and lanes outlive every job, including detached late jobs.
// Ports/allocators must be safe for concurrent calls. Configure distinct bounded
// lanes to keep provider latency and password work from consuming all DB slots.
// A use case runs once on its selected lane, including its synchronous store,
// mail and HTTP calls. Cancellation is not transaction rollback or replay.
Offload_Adapter :: struct {
	service:                      ^core.Service,
	password, database, provider: ^async.Offload_Pool,
	identity:                     Identity_Resolver,
	timeout:                      time.Duration,
}
Job :: struct {
	arena:        mem.Dynamic_Arena,
	allocator:    mem.Allocator,
	binding:      async.Budget_Binding,
	service:      ^core.Service,
	request:      mapping.Request,
	peer:         string,
	cancellation: server.Request_Context,
	response:     mapping.Response,
}

offload_handler :: proc(data: rawptr, conn: ^server.Connection, request: ^server.Request) -> server.Response {
	config := cast(^Offload_Adapter)data

	if config == nil || config.service == nil || request == nil || config.service.clock.now_unix == nil {
		return {status = .Internal_Server_Error}
	}

	route, matched := mapping.match(request.method, request.path)
	if !matched {
		return {status = .Not_Found}
	}
	request.route = route.pattern
	lane := select_lane(config, route.id)
	if lane == nil {
		return {status = .Service_Unavailable}
	}
	job := new_job(config.service, request.resources)
	if job == nil {
		return allocation_failure(request)
	}
	allocator := mem.dynamic_arena_allocator(&job.arena)
	peer, status := resolve_identity(conn, request, config.identity, allocator)

	if status != .None {
		drop(job)
		return {status = status}
	}

	job.peer = peer

	if !snapshot(job, request) {
		drop(job)
		return allocation_failure(request)
	}

	work := async.Offload_Work{data = job, run = run, drop = drop}
	response, ok := adapter.response(lane, &work, build, config.timeout)

	if !ok {
		drop(job)
		return allocation_failure(request)
	}

	return response
}

select_lane :: proc(config: ^Offload_Adapter, route: mapping.Route_ID) -> ^async.Offload_Pool {
	#partial switch route {
	case .handle_authorize, .handle_callback, .handle_token, .handle_link, .handle_email_request:
		return config.provider
	case .handle_create_account,
	     .handle_create_session,
	     .handle_password_change,
	     .handle_email_change,
	     .handle_account_delete,
	     .handle_identity_unlink,
	     .handle_email_redeem:
		return config.password
	}

	return config.database
}

new_job :: proc(service: ^core.Service, scope: async.Budget_Scope) -> ^Job {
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

	job, error := new(Job, allocator)

	if error != nil || job == nil {
		async.budget_binding_release(&binding)
		return nil
	}

	job.service, job.allocator, job.binding = service, allocator, binding
	mem.dynamic_arena_init(
		&job.arena,
		block_allocator = allocator,
		array_allocator = allocator,
		block_size = 16 * mem.Kilobyte,
		out_band_size = 8 * mem.Kilobyte,
	)

	return job
}

allocation_failure :: proc(request: ^server.Request) -> server.Response {
	if async.budget_managed(request.resources) {
		return {status = .Service_Unavailable, close_connection = true}
	}

	return {status = .Internal_Server_Error}
}

clone_headers :: proc(source: []server.Header, allocator: mem.Allocator) -> ([]server.Header, bool) {
	headers, error := make([]server.Header, len(source), allocator)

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

snapshot :: proc(job: ^Job, request: ^server.Request) -> bool {
	allocator := mem.dynamic_arena_allocator(&job.arena)
	job.request.allocator = allocator
	method, e1 := strings.clone(request.method, allocator)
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
	job.request.method, job.request.path, job.request.query = method, path, query
	job.request.headers, job.request.body = headers, body
	job.request.has_content_length = request.has_content_length || request.chunked
	retained, ok := server.retain_request_context(request.cancellation)
	if !ok {
		return false
	}
	job.cancellation = retained

	return true
}

run :: proc(data: rawptr, ctx: async.Offload_Work_Context) -> bool {
	job := cast(^Job)data
	if async.offload_cancelled(ctx) || server.request_cancelled(job.cancellation) {
		return false
	}
	call := core.Call {
		allocator     = job.request.allocator,
		peer_identity = job.peer,
		now_unix      = job.service.clock.now_unix(job.service.clock.data),
		now_tick      = time.tick_now(),
	}

	job.response = mapping.handle(job.service, call, &job.request)

	return true
}

build :: proc(data: rawptr, allocator: mem.Allocator) -> (server.Response, bool) {
	job := cast(^Job)data
	body, error := make([]u8, len(job.response.body), allocator)

	if error != nil {
		return {}, false
	}

	headers, headers_ok := clone_headers(job.response.headers, allocator)

	if !headers_ok {
		return {}, false
	}

	copy(body, job.response.body)

	return {status = job.response.status, headers = headers, body = body}, true
}

drop :: proc(data: rawptr) {
	job := cast(^Job)data
	allocator, binding := job.allocator, job.binding
	job.binding = {}
	server.release_request_context(&job.cancellation)
	mem.dynamic_arena_destroy(&job.arena)
	free(job, allocator)
	async.budget_binding_release(&binding)
}
