package saba_application

import assets_api "../assets"
import core "../core"
import modules_api "../modules"
import pages "../pages"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

delivery_test_field :: proc(response: core.Response, name: string) -> string {
	for header in response.headers {
		if strings.equal_fold(header.name, name) {
			return header.value
		}
	}
	return ""
}

// A reservation owns its path however the client spells it.
@(test)
handler_reservations_cover_encoded_paths :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-reserved-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	write :: proc(path, text: string) {
		assert(os.write_entire_file(path, text) == nil)
	}
	for sub in ([]string{"pages", "files", "files/private", "js", "js/internal"}) {
		assert(os.make_directory(fmt.tprintf("%s/%s", dir, sub)) == nil)
	}
	write(fmt.tprintf("%s/pages/admin.jsx", dir), "export default () => null;")
	write(fmt.tprintf("%s/pages/open.jsx", dir), "export default () => null;")
	write(fmt.tprintf("%s/shell.html", dir), "<html><head></head><body><!--saba:page--></body></html>")
	write(fmt.tprintf("%s/files/private/report.txt", dir), "members only")
	write(fmt.tprintf("%s/files/public.txt", dir), "everyone")
	write(fmt.tprintf("%s/js/internal/keys.js", dir), "export const key = 1")
	write(fmt.tprintf("%s/js/app.js", dir), "export const app = 1")
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	state := State {
		config = {
			handler_routes = {"/admin", "/files/private/", "/js/internal/"},
			assets = {{directory = fmt.tprintf("%s/files", dir), prefix = "/files/"}},
			modules = {
				{directory = fmt.tprintf("%s/js", dir), prefix = "/js/"},
				{directory = fmt.tprintf("%s/pages", dir), prefix = "/p/"},
			},
			pages = {
				directory = fmt.tprintf("%s/pages", dir),
				shell = fmt.tprintf("%s/shell.html", dir),
				module_prefix = "/p/",
			},
		},
	}
	defer {release_page_arena(state.page_arena)}
	if !testing.expect(t, prepare(&state, allocator)) {
		return
	}
	request := core.Request {
		method    = .GET,
		allocator = allocator,
	}
	for path in ([]string {
			"/admin",
			"/%61dmin",
			"/a%64min",
			"/files/private/report.txt",
			"/files/%70rivate/report.txt",
			"/files/private%2Freport.txt",
			"/js/internal/keys.js",
			"/js/%69nternal/keys.js",
			"/js/internal%2fkeys.js",
		}) {
		request.path = path
		response, claimed := builtin_response(&state, &request)
		testing.expectf(
			t,
			!claimed,
			"%s bypassed its reservation and was answered by a mount with %v",
			path,
			response.status,
		)
	}
	// Unreserved neighbours are still served, encoded or not.
	for item in ([]struct {
			path, body: string,
		} {
			{"/files/public.txt", "everyone"},
			{"/files/%70ublic.txt", "everyone"},
			{"/open", "data-saba-page"},
			{"/%6Fpen", "data-saba-page"},
		}) {
		request.path = item.path
		response, claimed := builtin_response(&state, &request)
		testing.expectf(t, claimed && response.status == .OK, "%s was not served", item.path)
		testing.expect(t, strings.contains(string(response.body), item.body))
		testing.expect_value(t, delivery_test_field(response, "X-Content-Type-Options"), "nosniff")
	}
	// A module mount is build input: none of its files has a URL.
	request.path = "/js/app.js"
	_, module_claimed := builtin_response(&state, &request)
	testing.expect(t, !module_claimed, "a module mount served a file")
	// A path that only decodes twice was never the reserved one.
	request.path = "/%2561dmin"
	_, twice := builtin_response(&state, &request)
	testing.expect(t, !twice)
	testing.expect(t, handler_route_reserved({"/admin"}, &request) == false)
}

// The framework's own modules reach the browser only inside a page's bundle.
@(test)
framework_modules_have_no_url_of_their_own :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	state: State
	request := core.Request {
		method    = .GET,
		allocator = mem.dynamic_arena_allocator(&arena),
	}
	for module in modules_api.BUILTIN_MODULES {
		request.path = module.url
		response, owned := builtin_response(&state, &request)
		testing.expectf(t, owned && response.status == .Not_Found, "%s answered %v", module.url, response.status)
	}
}

// Saba answers GET and HEAD under /__saba/; every other method is the application's.
@(test)
reserved_namespace_treats_methods_alike :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	state: State
	request := core.Request {
		allocator = mem.dynamic_arena_allocator(&arena),
	}
	paths := []string {
		modules_api.JSX_RUNTIME_URL,
		"/__saba/unknown",
		"/__saba",
		fmt.tprintf("%s0123456789abcdef/ui/page.js", pages.BUILD_PATH),
		// Without compiled pages, the error report path is like any other.
		pages.ERROR_REPORT_PATH,
	}
	for path in paths {
		request.path = path
		for method in ([]core.HTTP_Method{.GET, .HEAD}) {
			request.method = method
			_, owned := builtin_response(&state, &request)
			testing.expectf(t, owned, "%s %s reached the application", method, path)
		}
		for method in ([]core.HTTP_Method{.POST, .PUT, .DELETE, .OPTIONS}) {
			request.method = method
			response, owned := builtin_response(&state, &request)
			testing.expectf(t, !owned, "%s %s was answered with %v", method, path, response.status)
		}
	}
}

// A reservation of "/" is the root alone, not every path below it.
@(test)
a_root_reservation_leaves_other_paths_to_saba :: proc(t: ^testing.T) {
	request := core.Request {
		method    = .GET,
		path      = "/",
		allocator = context.temp_allocator,
	}
	testing.expect(t, handler_route_reserved([]string{"/"}, &request))
	request.path = "/js/app.js"
	testing.expect(t, !handler_route_reserved([]string{"/"}, &request))
	testing.expect(t, handler_route_reserved([]string{"/js/"}, &request))
}

delivery_test_handler :: proc(data: rawptr, connection: ^core.Connection, request: ^core.Request) -> core.Response {
	return core.make_response(request, .OK, {{"X-Frame-Options", "SAMEORIGIN"}}, transmute([]u8)string("handler"))
}

// Saba's own responses carry the configured fields; the handler's are its own.
@(test)
response_headers_reach_every_builtin_response :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-headers-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	for sub in ([]string{"pages", "files"}) {
		assert(os.make_directory(fmt.tprintf("%s/%s", dir, sub)) == nil)
	}
	assert(os.write_entire_file(fmt.tprintf("%s/pages/open.jsx", dir), "export default () => null;") == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/shell.html", dir), "<html><head></head><body><!--saba:page--></body></html>") == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/files/public.txt", dir), "everyone") == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	policy := "default-src 'self'; style-src 'self'"
	state := State {
		config = {
			server = {handler = delivery_test_handler},
			response_headers = {
				{"Content-Security-Policy", policy},
				{"X-Frame-Options", "DENY"},
				{"cache-control", "no-store"},
			},
			assets = {{directory = fmt.tprintf("%s/files", dir), prefix = "/files/"}},
			modules = {{directory = fmt.tprintf("%s/pages", dir), prefix = "/p/"}},
			pages = {
				directory = fmt.tprintf("%s/pages", dir),
				shell = fmt.tprintf("%s/shell.html", dir),
				module_prefix = "/p/",
			},
		},
	}
	defer {release_page_arena(state.page_arena)}
	if !testing.expect(t, prepare(&state, allocator)) {
		return
	}
	request := core.Request {
		method    = .GET,
		allocator = allocator,
	}
	// A file of the page's bundle.
	module_url: string
	for path in state.pages.build.files {
		if strings.has_suffix(path, ".mjs") { module_url = path }
	}
	for item in ([]struct {
			path:   string,
			status: core.HTTP_Status,
		} {
			{module_url, .OK},
			{"/__saba/missing.js", .Not_Found},
			{"/files/public.txt", .OK},
			{"/open", .OK},
		}) {
		request.path = item.path
		request.headers = nil
		response := handle_request(&state, nil, &request)
		testing.expectf(t, response.status == item.status, "%s answered %v", item.path, response.status)
		testing.expectf(t, delivery_test_field(response, "Content-Security-Policy") == policy, "%s has no policy", item.path)
		testing.expect_value(t, delivery_test_field(response, "X-Frame-Options"), "DENY")
		// The response's own Cache-Control wins over a configured one.
		if item.status == .OK {
			testing.expectf(t, delivery_test_field(response, "Cache-Control") != "no-store", "%s lost its cache policy", item.path)
		}
	}
	// A revalidation carries the policy too.
	request.path = module_url
	first := handle_request(&state, nil, &request)
	request.headers = {{"If-None-Match", delivery_test_field(first, "ETag")}}
	revalidated := handle_request(&state, nil, &request)
	testing.expect_value(t, revalidated.status, core.HTTP_Status.Not_Modified)
	testing.expect_value(t, delivery_test_field(revalidated, "Content-Security-Policy"), policy)
	// The prepared module's shared header storage was not written through.
	request.headers = nil
	direct, _ := builtin_response(&state, &request)
	testing.expect_value(t, delivery_test_field(direct, "Content-Security-Policy"), "")
	// The application handler's response is left as it made it.
	request.path = "/elsewhere"
	own := handle_request(&state, nil, &request)
	testing.expect_value(t, string(own.body), "handler")
	testing.expect_value(t, delivery_test_field(own, "X-Frame-Options"), "SAMEORIGIN")
	testing.expect_value(t, delivery_test_field(own, "Content-Security-Policy"), "")
}

@(test)
response_headers_are_checked_before_serving :: proc(t: ^testing.T) {
	context.logger = log.nil_logger()
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	for fields, index in ([][]core.Header {
			{{"Content-Length", "0"}},
			{{"Bad Name", "x"}},
			{{"X-Policy", "a\r\nInjected: b"}},
			{{"", "x"}},
			{{"X-Policy", strings.repeat("a", RESPONSE_HEADERS_MAX_BYTES, context.temp_allocator)}},
		}) {
		state := State {
			config = {response_headers = fields},
		}
		testing.expectf(t, !prepare(&state, mem.dynamic_arena_allocator(&arena)), "case %d was accepted", index)
	}
	// A policy near the budget is still accepted. The asset is large enough to
	// carry every representation field: type, encoding, ETag, cache and Vary.
	script := strings.repeat("export const answer = 42;\n", 200, context.temp_allocator)
	state := State {
		config = {
			response_headers = {{"Content-Security-Policy", strings.repeat("a", RESPONSE_HEADERS_MAX_BYTES - 64, context.temp_allocator)}},
			assets = {{files = {{"app.js", transmute([]u8)script}}, prefix = "/a/"}},
		},
	}
	if !testing.expect(t, prepare(&state, mem.dynamic_arena_allocator(&arena))) {
		return
	}
	// ...and the largest head Saba then sends still encodes within the limit.
	request := core.Request {
		method    = .GET,
		path      = "/a/app.js",
		headers   = {{"Accept-Encoding", "br"}},
		allocator = mem.dynamic_arena_allocator(&arena),
	}
	response := handle_request(&state, nil, &request)
	testing.expect_value(t, response.status, core.HTTP_Status.OK)
	buffer: [core.RESPONSE_HEADER_LIMIT]u8
	_, encoded := core.response_headers(response, buffer[:], keep_alive = true)
	testing.expect(t, encoded, "the head passed the response limit")
}

// encoding_cache reaches every prepared asset: a second start reads what the
// first one wrote.
@(test)
encoding_cache_keeps_prepared_encodings_between_starts :: proc(t: ^testing.T) {
	dir, made := os.make_directory_temp("", "saba-encoding-start-*", context.allocator)
	if !testing.expect(t, made == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	defer assets_api.set_encoding_cache("")
	assert(os.make_directory(fmt.tprintf("%s/files", dir)) == nil)
	text := strings.repeat("Saba keeps its prepared encodings between starts. ", 200, context.temp_allocator)
	assert(os.write_entire_file(fmt.tprintf("%s/files/app.js", dir), text) == nil)
	cache := fmt.tprintf("%s/encodings", dir)
	for start in 0 ..< 2 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		allocator := mem.dynamic_arena_allocator(&arena)
		state := State {
			config = {
				server = {handler = delivery_test_handler},
				assets = {{directory = fmt.tprintf("%s/files", dir), prefix = "/files/"}},
				encoding_cache = cache,
			},
		}
		if !testing.expectf(t, prepare(&state, allocator), "start %d failed", start) {
			return
		}
		handle, open_err := os.open(cache)
		if !testing.expect(t, open_err == nil, "the cache directory was not created") {
			return
		}
		entries, _ := os.read_directory(handle, -1, context.temp_allocator)
		os.close(handle)
		brotli, gzip := 0, 0
		for entry in entries {
			if strings.has_suffix(entry.name, ".br11") {brotli += 1}
			if strings.has_suffix(entry.name, ".gz") {gzip += 1}
		}
		testing.expectf(t, brotli >= 1 && gzip >= 1, "start %d left %d Brotli and %d gzip entries", start, brotli, gzip)
	}
}

// A write a browser sends from another site never reaches the handler.
@(test)
cross_site_writes_stop_before_the_handler :: proc(t: ^testing.T) {
	context.logger = log.nil_logger()
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	calls := 0
	state := State {
		config = {
			server = {
				handler_data = &calls,
				handler = proc(data: rawptr, _: ^core.Connection, request: ^core.Request) -> core.Response {
					(^int)(data)^ += 1
					return core.make_response(request, .OK, nil, nil)
				},
			},
			response_headers = {{"X-Policy", "kept"}},
			trusted_origins = {"https://admin.example.com"},
		},
	}
	if !testing.expect(t, prepare(&state, mem.dynamic_arena_allocator(&arena))) {
		return
	}
	send :: proc(state: ^State, method: core.HTTP_Method, site, origin: string, allocator: mem.Allocator) -> core.Response {
		request := core.Request {
			method    = method,
			path      = "/items/1",
			headers   = {{"Host", "app.example.com"}, {"Sec-Fetch-Site", site}, {"Origin", origin}},
			allocator = allocator,
		}
		return handle_request(state, nil, &request)
	}
	allocator := mem.dynamic_arena_allocator(&arena)
	forged := send(&state, .POST, "cross-site", "https://evil.example", allocator)
	testing.expect_value(t, forged.status, core.HTTP_Status.Forbidden)
	testing.expect_value(t, calls, 0)
	policy := ""
	for header in forged.headers {if header.name == "X-Policy" {policy = header.value}}
	testing.expect_value(t, policy, "kept")
	testing.expect_value(t, send(&state, .POST, "same-origin", "https://app.example.com", allocator).status, core.HTTP_Status.OK)
	testing.expect_value(t, send(&state, .PATCH, "same-site", "https://admin.example.com", allocator).status, core.HTTP_Status.OK)
	testing.expect_value(t, send(&state, .GET, "cross-site", "https://evil.example", allocator).status, core.HTTP_Status.OK)
	testing.expect_value(t, calls, 3)
	// An application that checks for itself turns the default off.
	state.config.cross_origin_writes = true
	testing.expect_value(t, send(&state, .DELETE, "cross-site", "https://evil.example", allocator).status, core.HTTP_Status.OK)
	testing.expect_value(t, calls, 4)
}
