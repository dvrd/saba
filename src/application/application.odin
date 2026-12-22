// Database-free composition of the lean server and selected reusable adapters.
package saba_application

import core "../core"
import actions_api "../actions"
import assets_api "../assets"
import modules_api "../modules"
import pages_api "../pages"
import development "../development"
import rt "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

Config :: struct {
	server:               core.Server,
	modules:              []modules_api.Module_Mount,
	// Zero fields select the asset defaults for compiled module mounts.
	module_limits:        assets_api.Asset_Limits,
	assets:               []assets_api.Asset_Mount,
	asset_limits:         assets_api.Asset_Limits,
	pages:                pages_api.Page_Mount,
	// Typed server actions, answered at POST /__saba/actions/<name> and
	// imported by pages from "saba/actions". See actions.Actions.
	actions:              actions_api.Actions,
	// A directory where the Brotli and gzip encodings of modules, assets and
	// pages are kept across restarts, so a start whose content did not change
	// does not compress it again. Each file is checked against its body before
	// use. Empty keeps nothing between starts.
	encoding_cache:       string,
	// Paths owned by the application handler ahead of asset mounts and pages. An entry ending in "/" also owns descendants of that directory.
	handler_routes:       []string,
	// Added to every response Saba answers itself: build files and other paths
	// under /__saba/, asset mounts and pages, including their 304s and 404s. Security policy belongs here (Content-Security-Policy,
	// X-Frame-Options, Referrer-Policy). A field the response already carries
	// keeps its own value. Responses from the application handler get none of
	// these: the handler sets its own. Names and values are borrowed until serve
	// returns.
	response_headers:     []core.Header,
	// A POST, PUT, PATCH or DELETE that a browser sends from another site is
	// refused with 403 before any handler runs: see core.cross_origin_refused.
	// List here the exact origins allowed to write anyway, such as
	// "https://admin.example.com".
	trusted_origins:      []string,
	// Turns that check off, for an application that does its own.
	cross_origin_writes:  bool,
	development:          bool,
	hot_reload_directory: string,
	// Optional handler adapter; mutually exclusive with server.handler.
	// Uses server.handler_data and receives only call-scoped borrows.
	dispatch:             proc(data: rawptr, view: ^Dispatch_Context) -> core.Response,
}

Dispatch_Context :: struct {
	connection: ^core.Connection,
	request:    ^core.Request,
	// Nil outside development. Borrow only until the handler returns.
	reload:     ^development.Reload_State,
}

State :: struct {
	config:      Config,
	assets:      []assets_api.Asset_Cache,
	pages:       pages_api.Page_Cache,
	page_lock:   sync.RW_Mutex,
	page_arena:  ^mem.Dynamic_Arena,
	reload:      development.Reload_State,
}

// Config, handler state and any borrowed inputs remain valid until return.
// Preparation precedes listening; watcher and prepared storage retire after serve.
serve :: proc(config: Config) -> (ok: bool) {
	if (config.server.handler == nil) == (config.dispatch == nil) {
		log.error("Exactly one application handler is required")
		return false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	state := State {
		config = config,
	}
	defer { release_page_arena(state.page_arena) }

	defer assets_api.destroy_assets(&state.assets, allocator)
	if !prepare(&state, allocator) {
		return false
	}
	watcher: ^thread.Thread
	defer {
		sync.atomic_store(&state.reload.stopped, true)

		if watcher != nil {
			thread.join(watcher)
			thread.destroy(watcher)
		}
	}

	if config.development {
		watcher = start_watcher(&state)
		if watcher == nil {
			return false
		}
	}

	server := config.server
	server.handler, server.handler_data = handle_request, &state

	return core.serve(server)
}

// The handler's own routes are never prefetched as pages, and neither they nor
// the asset mounts open in a layout. Pages import the
// application's actions from "saba/actions".
page_mount :: proc(config: Config, allocator: mem.Allocator) -> pages_api.Page_Mount {
	mount := config.pages
	mount.templates.actions_module = actions_api.client_module(config.actions.list, modules_api.HTTP_URL, allocator)
	if len(config.handler_routes) > 0 {
		excluded := make([]string, len(config.handler_routes) + len(mount.templates.prefetch_exclude), allocator)
		copy(excluded, config.handler_routes)
		copy(excluded[len(config.handler_routes):], mount.templates.prefetch_exclude)
		mount.templates.prefetch_exclude = excluded
	}
	if len(mount.templates.layouts) > 0 {
		reserved := make([dynamic]string, allocator)
		append(&reserved, ..mount.templates.reserved_paths)
		append(&reserved, ..config.handler_routes)
		for asset in config.assets {
			append(&reserved, asset.prefix if asset.prefix != "" else assets_api.DEFAULT_ASSET_PREFIX)
		}
		mount.templates.reserved_paths = reserved[:]
	}
	return mount
}

prepare :: proc(state: ^State, allocator: mem.Allocator) -> bool {
	config := &state.config
	for path in config.handler_routes {
		if !strings.has_prefix(path, "/") || strings.contains_any(path, "?#%\\") ||
		   strings.contains(path, "//") || path == "/__saba" || strings.has_prefix(path, "/__saba/") {
			log.errorf("Invalid application route reservation: %s", path)
			return false
		}
	}
	header_bytes := 0
	for field in config.response_headers {
		// The server frames the body itself, so a configured length is always wrong.
		if strings.equal_fold(field.name, "Content-Length") {
			log.error("Response header Content-Length cannot be configured")
			return false
		}
		// An empty name is a fault with no name to report, so test the reason.
		if name, reason := core.response_header_fault({field}, .Close, 0); reason != "" {
			log.errorf("Invalid response header %q: %s", name, reason)
			return false
		}
		header_bytes += len(field.name) + len(field.value) + len(": \r\n")
	}
	if header_bytes > RESPONSE_HEADERS_MAX_BYTES {
		log.errorf("Response headers take %d bytes; at most %d fit beside Saba's own", header_bytes, RESPONSE_HEADERS_MAX_BYTES)
		return false
	}
	if !assets_api.set_encoding_cache(config.encoding_cache) {
		return false
	}
	if reason, accepted := actions_api.check_actions(config.actions.list); !accepted {
		log.error(reason)
		return false
	}
	if config.actions.types_file != "" {
		declarations := actions_api.declarations(config.actions.list, context.temp_allocator)
		if error := os.write_entire_file(config.actions.types_file, transmute([]u8)declarations); error != nil {
			log.errorf("Could not write action types to %s: %v", config.actions.types_file, error)
			return false
		}
	}
	// Module mounts are read and compiled only as input to the page build.
	build_modules, valid := modules_api.prepare_module_mounts(config.modules, allocator, config.module_limits)
	if !valid {
		log.error("Could not prepare module mounts")
		return false
	}
	error: assets_api.Asset_Error
	state.assets, error = assets_api.prepare_assets_bounded(config.assets, config.asset_limits, allocator)

	if error.kind != .None {
		log.errorf(
			"Asset preload failed: %v mount=%d limit=%d observed=%d",
			error.kind,
			error.mount_index,
			error.limit,
			error.observed,
		)
		return false
	}

	state.pages, valid = pages_api.prepare_pages(page_mount(config^, allocator), config.development, allocator, build_modules)
	if !valid {
		log.error("Could not prepare pages")
	}
	return valid
}

// The configured fields' share of the encoded response head. The rest of
// core.RESPONSE_HEADER_LIMIT is left for the status line, Date, framing and the
// representation fields Saba sets (type, encoding, ETag, cache, Vary): a head
// over the limit would turn every response Saba serves into a bodyless 500.
RESPONSE_HEADERS_MAX_BYTES :: core.RESPONSE_HEADER_LIMIT - 2048

// Appends each field the response does not already carry, compared without
// case. The list is copied into the request's allocator: a prepared response
// may share its header storage.
add_response_headers :: proc(request: ^core.Request, response: ^core.Response, fields: []core.Header) -> bool {
	missing := 0
	for field in fields {
		if !carries_header(response.headers, field.name) { missing += 1 }
	}
	if missing == 0 {
		return true
	}
	stored, err := make([]core.Header, len(response.headers) + missing, request.allocator)
	if err != nil {
		return false
	}
	copy(stored, response.headers)
	count := len(response.headers)
	for field in fields {
		if !carries_header(response.headers, field.name) {
			stored[count] = field
			count += 1
		}
	}
	response.headers = stored
	return true
}

carries_header :: proc(headers: []core.Header, name: string) -> bool {
	for header in headers {
		if strings.equal_fold(header.name, name) { return true }
	}
	return false
}

// A reservation owns a path however the client spelled it. Asset, module and
// page mounts match the percent-decoded path, so the reservation must as well:
// otherwise /%61dmin would reach the page that /admin was reserved to guard.
handler_route_reserved :: proc(routes: []string, request: ^core.Request) -> bool {
	if len(routes) == 0 {
		return false
	}
	paths := [2]string{request.path, ""}
	count := 1
	if strings.contains(request.path, "%") {
		if decoded, ok := net.percent_decode(request.path, request.allocator); ok && decoded != request.path {
			paths[1] = decoded
			count = 2
		}
	}
	for candidate in paths[:count] {
		for path in routes {
			if candidate == path || (len(path) > 1 && strings.has_suffix(path, "/") && strings.has_prefix(candidate, path)) {
				return true
			}
		}
	}
	return false
}

start_watcher :: proc(state: ^State) -> ^thread.Thread {
	directory := state.config.hot_reload_directory
	if directory == "" {
		directory = "web"
	}
	compiled := has_pages(state.config)
	signature, ready := development.web_signature(directory, nil, compiled)
	if !ready {
		log.errorf("Could not scan the hot reload directory %s", directory)
		return nil
	}
	state.reload = {
		directory         = directory,
		initial_signature = signature,
		logger            = context.logger,
	}
	if compiled {
		state.reload.before_reload = rebuild_pages
		state.reload.reload_data = state
	}

	return thread.create_and_start_with_poly_data(&state.reload, development.watch_web)
}

handle_request :: proc(data: rawptr, connection: ^core.Connection, request: ^core.Request) -> core.Response {
	state := cast(^State)data
	if !state.config.cross_origin_writes && core.cross_origin_refused(request, state.config.trusted_origins) {
		response := core.cross_origin_response(request)
		if !add_response_headers(request, &response, state.config.response_headers) {
			response.status = .Internal_Server_Error
			response.headers, response.body = nil, nil
		}
		return response
	}
	response, matched := builtin_response(state, request)

	if matched && !add_response_headers(request, &response, state.config.response_headers) {
		response.status = .Internal_Server_Error
		response.headers, response.body = nil, nil
		return response // Preserve transferred owners for the core's rejection disposal.
	}
	if !matched {
		if state.config.dispatch != nil {
			view := Dispatch_Context {
				connection = connection,
				request    = request,
			}

			if state.config.development {
				view.reload = &state.reload
			}
			response = state.config.dispatch(state.config.server.handler_data, &view)
		} else {
			response = state.config.server.handler(state.config.server.handler_data, connection, request)
		}
	}

	if state.config.development && !core.stream_present(response.stream) && development.reload_html_response(response) {
		body, ok := development.inject_reload_client(response.body, request.allocator)

		if !ok {
			response.status = .Internal_Server_Error
			response.headers, response.body = nil, nil
			return response // Preserve transferred owners for the core's rejection disposal.
		}

		if body != nil {
			response.body = body
		}
	}

	return response
}

builtin_response :: proc(state: ^State, request: ^core.Request) -> (core.Response, bool) {
	if state.config.development {
		response, matched := development.handle(&state.reload, request)
		if matched {
			return response, true
		}
	}

	// Compiled pages report their errors here; see Template_Build.client_errors.
	if request.method == .POST && request.path == pages_api.ERROR_REPORT_PATH &&
	   has_pages(state.config) && !state.config.pages.templates.client_errors.disabled {
		_ = core.match_route(request, request.method, request.path)
		reloadable := state.config.development
		if reloadable { sync.rw_mutex_shared_lock(&state.page_lock) }
		defer if reloadable { sync.rw_mutex_shared_unlock(&state.page_lock) }
		return pages_api.serve_error_report(request, state.pages), true
	}
	// Actions answer every method under their path, so a GET is told to POST.
	if len(state.config.actions.list) > 0 && strings.has_prefix(request.path, actions_api.ACTIONS_PATH) {
		_ = core.match_route(request, request.method, "/__saba/actions/:name")
		return actions_api.serve_action(request, &state.config.actions, {state, action_page})
	}
	// Saba owns GET and HEAD under /__saba/, the error reports above and the
	// actions. Every other method there belongs to the application handler.
	if request.path == "/__saba" || strings.has_prefix(request.path, "/__saba/") {
		if request.method != .GET && request.method != .HEAD {
			return {}, false
		}
		if strings.has_prefix(request.path, pages_api.BUILD_PATH) { return page_response(state, request, true) }
		return core.not_found(request), true
	}
	if handler_route_reserved(state.config.handler_routes, request) {
		return {}, false
	}
	response, matched := assets_api.serve_assets(request, state.assets, state.config.development)
	if matched {
		return response, true
	}
	return page_response(state, request, false)
}

// The page a form was sent from, for an action to show again with its values
// and messages when no script ran.
action_page :: proc(data: rawptr, request: ^core.Request, path: string, allocator: mem.Allocator) -> ([]u8, bool) {
	state := cast(^State)data
	if !has_pages(state.config) {
		return nil, false
	}
	reloadable := state.config.development
	if reloadable { sync.rw_mutex_shared_lock(&state.page_lock) }
	defer if reloadable { sync.rw_mutex_shared_unlock(&state.page_lock) }
	return pages_api.page_document(request, state.pages, path, allocator)
}

// Production builds live for the server's lifetime. A development rebuild runs
// on the watcher thread and can release the old build after readers finish.
page_response :: proc(state: ^State, request: ^core.Request, asset: bool) -> (core.Response, bool) {
	reloadable := state.config.development && has_pages(state.config)
	if reloadable { sync.rw_mutex_shared_lock(&state.page_lock) }
	defer if reloadable { sync.rw_mutex_shared_unlock(&state.page_lock) }
	response: core.Response
	matched: bool
	if asset {
		response, matched = pages_api.serve_build_asset(request, state.pages)
	} else {
		response, matched = pages_api.serve_prepared_pages(request, state.pages, state.config.development)
	}
	if reloadable && matched {
		// Prepared body storage and captured pattern names borrow this build.
		// Headers are literals, application config, or allocated per request.
		if len(response.body) > 0 {
			owned, err := slice.clone(response.body, request.allocator)
			if err != nil { core.discard_response(&response); return {status = .Internal_Server_Error}, true }
			response.body = owned
		}
		request.route, _ = strings.clone(request.route, request.allocator)
		for &param in request.path_parameters[:request.path_parameter_count] {
			param.name, _ = strings.clone(param.name, request.allocator)
		}
	}
	return response, matched
}

// Pages of either kind make a build, which development rebuilds on change.
has_pages :: proc(config: Config) -> bool {
	return len(config.pages.templates.pages) > 0 || pages_api.legacy_pages(config.pages)
}

release_page_arena :: proc(arena: ^mem.Dynamic_Arena) {
	if arena != nil {
		mem.dynamic_arena_destroy(arena)
		free(arena, rt.heap_allocator())
	}
}

rebuild_pages :: proc(data: rawptr) -> (published: bool) {
	state := cast(^State)data
	arena := new(mem.Dynamic_Arena, rt.heap_allocator())
	mem.dynamic_arena_init(arena, rt.heap_allocator(), rt.heap_allocator())
	defer if !published { release_page_arena(arena) }
	allocator := mem.dynamic_arena_allocator(arena)
	mounts, ok := modules_api.prepare_module_mounts(state.config.modules, allocator, state.config.module_limits)
	if !ok {
		log.error("Page rebuild failed while compiling module mounts; the previous build stays active")
		return false
	}
	next, ready := pages_api.prepare_pages(page_mount(state.config, allocator), true, allocator, mounts)
	if !ready {
		log.error("Page rebuild failed; the previous build stays active")
		return false
	}
	// There is one watcher/writer. Keep the immediately preceding build, so a
	// page opened before the change still loads its files until it reloads.
	// Copy outside the publication lock.
	previous := state.pages.build
	// A rebuild of unchanged content names the same generation and already holds it.
	if previous.id != next.build.id {
		prefix := fmt.tprintf("%s%s/", pages_api.BUILD_PATH, previous.id)
		for path, rep in previous.files {
			if !strings.has_prefix(path, prefix) { continue }
			owned_path, key_err := strings.clone(path, allocator)
			if key_err != nil {
				log.error("Page rebuild could not retain the previous generation")
				return false
			}
			clone := rep
			for body in ([]^[]u8{&clone.body, &clone.gzip.body, &clone.brotli.body}) {
				if len(body^) == 0 { continue }
				owned, err := slice.clone(body^, allocator)
				if err != nil {
					log.error("Page rebuild could not retain the previous generation")
					return false
				}
				body^ = owned
			}
			next.build.files[owned_path] = clone
		}
	}
	sync.rw_mutex_lock(&state.page_lock)
	old := state.page_arena
	state.page_arena = arena
	state.pages = next
	sync.rw_mutex_unlock(&state.page_lock)
	// Readers of the old build copied what they borrowed under the lock.
	release_page_arena(old)
	return true
}
