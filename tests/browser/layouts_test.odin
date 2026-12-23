package saba_ui_test

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "core:os"
import application "shared:saba/application"
import server "shared:saba/core"
import pages "shared:saba/pages"

// What the driver's layouts mode saw (tests/browser/driver/layouts.mjs).
Layouts_Report :: struct {
	checks:   int,
	failures: []string,
}

Layouts_Server :: struct {
	control: server.Server_Control,
	done:    bool,
	ok:      bool,
	lock:    sync.Mutex,
	// The messages of the errors pages reported.
	reports: [dynamic]string,
}

LAYOUT_FIXTURE :: "tests/fixtures/ui_layout/"

layout_fixture_page :: proc(path, layout, file: string) -> pages.Compiled_Page {
	variants := make([]pages.Template_Variant, 1, context.temp_allocator)
	variants[0] = {
		language       = "en",
		source_file    = fmt.tprintf("%s%s.jsx", LAYOUT_FIXTURE, file),
		module_url     = fmt.tprintf("/ui/%s.js", file),
		recovery_label = "Reload",
		data           = `{"unit":"box"}` if file == "item" else "",
	}
	return {path = path, layout = layout, variants = variants}
}

// The layouts, and the pages that need nothing of a request.
layout_fixture_build :: proc() -> pages.Template_Build {
	context.allocator = context.temp_allocator
	layouts := make([]pages.Page_Layout, 2)
	for file, i in ([]string{"desk", "other-layout"}) {
		variants := make([]pages.Layout_Variant, 1)
		variants[0] = {source_file = fmt.tprintf("%s%s.jsx", LAYOUT_FIXTURE, file), module_url = fmt.tprintf("/ui/%s.js", file)}
		layouts[i] = {name = "desk" if i == 0 else "other", variants = variants}
	}
	compiled := make([dynamic]pages.Compiled_Page)
	append(
		&compiled,
		layout_fixture_page("/", "desk", "home"),
		layout_fixture_page("/items/[id]", "desk", "item"),
		layout_fixture_page("/broken", "desk", "broken"),
		layout_fixture_page("/form", "desk", "form"),
		layout_fixture_page("/draft", "desk", "draft"),
		layout_fixture_page("/docs/[...rest]", "desk", "docs"),
		layout_fixture_page("/all/[[...rest]]", "desk", "docs"),
		layout_fixture_page("/one/[name]", "desk", "docs"),
		layout_fixture_page("/other", "other", "plain"),
		layout_fixture_page("/plain", "", "plain"),
	)
	return {head = `<link rel="stylesheet" href="/api/style.css"><link rel="icon" href="data:,">`, layouts = layouts, pages = compiled[:]}
}

serve_layouts :: proc(s: ^Layouts_Server) {
	logger := log.create_console_logger(.Error)
	defer log.destroy_console_logger(logger)
	context.logger = logger
	private := layout_fixture_page("/private", "desk", "home")
	private.authorize = proc(_: rawptr, request: ^server.Request) -> (server.Response, bool) {
		return server.make_response(request, .See_Other, {{"Location", "/login"}}), false
	}
	templates := layout_fixture_build()
	templates.pages[1].starts = proc(_: rawptr, request: ^server.Request) -> []string {
		starts := make([]string, 1, request.allocator)
		starts[0] = fmt.aprintf("/api/items/%s", request.path_parameters[0].value, allocator = request.allocator)
		return starts
	}
	compiled := make([dynamic]pages.Compiled_Page, context.temp_allocator)
	append(&compiled, ..templates.pages)
	append(&compiled, private)
	templates.pages = compiled[:]
	templates.client_errors = {
		data = s,
		on_report = proc(data: rawptr, report: ^pages.Client_Error) {
			s := cast(^Layouts_Server)data
			sync.mutex_lock(&s.lock)
			defer sync.mutex_unlock(&s.lock)
			append(&s.reports, strings.clone(report.message, s.reports.allocator))
		},
	}
	s.ok = application.serve(
		{
			server = {
				address = "127.0.0.1",
				workers = 1,
				control = &s.control,
				handler_data = s,
				handler = layouts_handler,
			},
			handler_routes = {"/api/", "/login", "/reports"},
			modules = {{directory = LAYOUT_FIXTURE, prefix = "/ui/"}},
			pages = {
				// Pages of a shell, in the same layout. The module mount holds them.
				files = {{name = "legacy/one.jsx"}, {name = "legacy/two.jsx"}},
				module_prefix = "/ui/",
				shell_source = `<!doctype html><html lang="en"><head><title></title></head><body><div id="app"></div><!--saba:page--></body></html>`,
				layout = "desk",
				templates = templates,
			},
		},
	)
	sync.atomic_store(&s.done, true)
}

layouts_handler :: proc(data: rawptr, _: ^server.Connection, request: ^server.Request) -> server.Response {
	s := cast(^Layouts_Server)data
	text :: proc(request: ^server.Request, type, body: string) -> server.Response {
		return server.make_response(request, .OK, {{"Content-Type", type}, {"Cache-Control", "no-store"}}, transmute([]u8)body)
	}
	sync.mutex_lock(&s.lock)
	defer sync.mutex_unlock(&s.lock)
	switch {
	case request.path == "/login":
		return text(request, "text/html; charset=utf-8", "<!doctype html><title>Sign in</title><h1 id=\"login\">Sign in</h1>")
	case request.path == "/reports":
		body, _ := json.marshal(s.reports[:], allocator = request.allocator)
		return text(request, "application/json", string(body))
	case request.path == "/api/style.css":
		return text(request, "text/css", ".tall{height:2000px}")
	case strings.has_prefix(request.path, "/api/items/"):
		return text(request, "application/json", fmt.aprintf(`{{"name":"Item number %s"}}`, request.path[len("/api/items/"):], allocator = request.allocator))
	}
	return server.not_found(request)
}

@(test)
layouts_stay_between_their_pages_in_chromium :: proc(t: ^testing.T) {layouts_fixture(t, .Chromium)}

@(test)
layouts_stay_between_their_pages_in_firefox :: proc(t: ^testing.T) {layouts_fixture(t, .Firefox)}

@(test)
layouts_stay_between_their_pages_in_webkit :: proc(t: ^testing.T) {layouts_fixture(t, .WebKit)}

layouts_fixture :: proc(t: ^testing.T, engine: Engine) {
	testing.set_fail_timeout(t, engine_timeout(engine, 120 * time.Second))
	if !engine_enter(t, engine, "the layouts fixture") {
		return
	}
	defer engine_leave(engine)
	state: Layouts_Server
	state.reports = make([dynamic]string, context.temp_allocator)
	worker := thread.create_and_start_with_poly_data(&state, serve_layouts)
	if !testing.expect(t, worker != nil, "could not start the layouts fixture") {
		return
	}
	defer {
		server.stop_server(&state.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, state.ok, "Saba could not prepare or serve the layouts fixture")
	}
	deadline := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server.server_ready(&state.control) && !sync.atomic_load(&state.done) && time.tick_since(deadline) < 0 {
		time.sleep(time.Millisecond)
	}
	endpoint, ready := server.server_endpoint(&state.control)
	if !testing.expect(t, ready && endpoint.port > 0, "Saba did not publish the layouts endpoint") {
		return
	}
	run_layouts_driver(t, engine, "layouts", fmt.tprintf("http://127.0.0.1:%d", endpoint.port))
}

// Plays a mode of the driver that answers with a Layouts_Report.
run_layouts_driver :: proc(t: ^testing.T, engine: Engine, mode, target: string) {
	command := driver_command(engine, mode, target, 5)
	if engine == .Chromium {
		with_browser := make([]string, len(command) + 1, context.temp_allocator)
		copy(with_browser, command)
		with_browser[len(command)] = chromium_path()
		command = with_browser
	}
	result, stdout, stderr, failure := os.process_exec({command = command}, context.temp_allocator)
	if !testing.expectf(t, failure == nil, "could not run the %s driver: %v", mode, failure) {
		return
	}
	if result.exit_code == ENGINE_SKIP {
		log.warnf("Skipping the %s fixture in %s: %s", mode, engine_name(engine), string(stdout))
		return
	}
	report: Layouts_Report
	if !testing.expectf(
		t,
		result.success && json.unmarshal(stdout, &report, allocator = context.temp_allocator) == nil,
		"%s %s driver failed (exit %d):\n%s\n%s",
		engine_name(engine),
		mode,
		result.exit_code,
		string(stdout),
		string(stderr),
	) {
		return
	}
	testing.expect(t, report.checks > 0, "the driver checked nothing")
	for failed in report.failures {
		testing.expectf(t, false, "%s: %s", engine_name(engine), failed)
	}
}
