package saba_application

import core "../core"
import modules "../modules"
import pages "../pages"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import surf "shared:surf"

Module_Fixture :: struct {
	control: core.Server_Control,
	config:  Config,
	ok:      bool,
}

// Development builds a legacy page into a bundle, as a release does, and the
// watcher builds it again when its source changes. A module has no URL of its
// own, and a source that no longer compiles leaves the previous build serving.
@(test)
development_rebuilds_legacy_page_bundles_on_change :: proc(t: ^testing.T) {
	root, error := os.make_directory_temp("", "saba-module-*", context.temp_allocator)
	assert(error == nil)
	defer os.remove_all(root)
	directory := fmt.tprintf("%s/pages", root)
	assert(os.make_directory(directory) == nil)
	source := fmt.tprintf("%s/view.jsx", directory)
	assert(os.write_entire_file(source, "export const title = 'View'; export default () => <h1>first-text</h1>;") == nil)
	shell := fmt.tprintf("%s/shell.html", root)
	assert(os.write_entire_file(shell, "<html><head></head><body><main id=\"app\"><!--saba:page--></main></body></html>") == nil)

	fixture: Module_Fixture
	fixture.config = {
		server = {
			control = &fixture.control,
			workers = 1,
			port = 0,
			handler = proc(_: rawptr, _: ^core.Connection, _: ^core.Request) -> core.Response {
				return {status = .Accepted}
			},
		},
		modules = []modules.Module_Mount{{directory = directory, prefix = "/js/"}},
		pages = pages.Page_Mount{directory = directory, shell = shell, module_prefix = "/js/"},
		development = true,
		hot_reload_directory = root,
	}
	worker := thread.create_and_start_with_poly_data(
		&fixture,
		proc(f: ^Module_Fixture) {f.ok = serve(f.config)},
	)
	assert(worker != nil)
	defer {
		core.stop_server(&fixture.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, fixture.ok)
	}
	// A startup bound only: generous, since a loaded machine can take seconds
	// to start serve, and nothing here measures it.
	deadline := time.tick_add(time.tick_now(), 60 * time.Second)
	for !core.server_ready(&fixture.control) && time.tick_diff(time.tick_now(), deadline) > 0 {
		time.sleep(time.Millisecond)
	}
	endpoint, ready := core.server_endpoint(&fixture.control)
	if !testing.expect(t, ready) {
		return
	}
	get :: proc(port: int, path: string) -> (status: core.HTTP_Status, body: string) {
		url := fmt.tprintf("http://127.0.0.1:%d%s", port, path)
		response, err := surf.execute({method = .GET, url = url}, {allow_http = true, timeout = 5 * time.Second})
		assert(err.cause == nil)
		defer surf.response_destroy(&response)
		return response.status, strings.clone(string(response.body), context.temp_allocator)
	}
	// The page's code: the bundle its data-saba-page script starts.
	page_code :: proc(port: int) -> string {
		status, html := get(port, "/view")
		if status != .OK {
			return ""
		}
		marker := `<script type="module" src="/__saba/build/`
		at := strings.index(html, marker)
		if at < 0 || !strings.contains(html, "data-saba-page") {
			return ""
		}
		rest := html[at + len(`<script type="module" src="`):]
		_, code := get(port, rest[:strings.index_byte(rest, '"')])
		return code
	}
	port := int(endpoint.port)
	testing.expect(t, strings.contains(page_code(port), "first-text"), "the page's bundle lacks its text")
	module_status, _ := get(port, "/js/view.js")
	testing.expect_value(t, module_status, .Accepted) // The application's, not a module.

	// Each wait is a bound for the watcher's rebuild, not a measurement.
	rebuilt_to :: proc(port: int, text: string) -> bool {
		deadline := time.tick_add(time.tick_now(), 30 * time.Second)
		for time.tick_diff(time.tick_now(), deadline) > 0 {
			if strings.contains(page_code(port), text) {
				return true
			}
			time.sleep(50 * time.Millisecond)
		}
		return false
	}
	assert(os.write_entire_file(source, "export const title = 'View'; export default () => <h1>second-text</h1>;") == nil)
	testing.expect(t, rebuilt_to(port, "second-text"), "the change was not rebuilt")

	// A broken source fails the rebuild; the last good build keeps serving.
	assert(os.write_entire_file(source, "export default () => <b></p>;") == nil)
	time.sleep(time.Second)
	testing.expect(t, strings.contains(page_code(port), "second-text"), "a failed rebuild replaced the last good build")
	missing, _ := get(port, "/missing")
	testing.expect_value(t, missing, .Accepted)
}
