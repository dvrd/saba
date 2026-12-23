package saba_ui_test

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:path/slashpath"
import "core:testing"
import "core:time"
import application "shared:saba/application"
import server "shared:saba/core"

// The addresses the export writes a document for, and the page of each. A
// static host has no routes, so each address a reader may open needs its file.
STATIC_DOCUMENTS :: [][2]string {
	{"/index", "/"},
	{"/items/7", "/items/:id"},
	{"/items/8", "/items/:id"},
	{"/form", "/form"},
	{"/draft", "/draft"},
	{"/plain", "/plain"},
}

write_static_file :: proc(root, path: string, body: []u8) -> bool {
	file := fmt.tprintf("%s%s", root, path)
	if os.make_directory_all(slashpath.dir(file, context.temp_allocator)) != nil && !os.exists(slashpath.dir(file, context.temp_allocator)) {
		return false
	}
	return os.write_entire_file(file, body) == nil
}

// Builds the fixture as an application that exports its pages does: no server
// runs, and every file goes to the directory under its own path.
export_layouts :: proc(t: ^testing.T, root: string) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	templates := layout_fixture_build()
	templates.navigation = .Files
	state := application.State {
		config = {
			server = {handler = proc(_: rawptr, _: ^server.Connection, request: ^server.Request) -> server.Response {return server.not_found(request)}},
			handler_routes = {"/api/"},
			modules = {{directory = LAYOUT_FIXTURE, prefix = "/ui/"}},
			pages = {templates = templates},
		},
	}
	if !testing.expect(t, application.prepare(&state, allocator), "could not build the static export") {
		return false
	}
	for path, file in state.pages.build.files {
		if !testing.expectf(t, write_static_file(root, path, file.body), "could not write %s", path) {
			return false
		}
	}
	for document in STATIC_DOCUMENTS {
		body := state.pages.build.documents[document[1]].variants["en"].body
		if !testing.expectf(t, len(body) > 0 && write_static_file(root, fmt.tprintf("%s.html", document[0]), body), "could not write %s", document[0]) {
			return false
		}
	}
	return write_static_file(root, "/api/style.css", transmute([]u8)string(".tall{height:2000px}"))
}

@(test)
exported_layouts_open_in_place_in_chromium :: proc(t: ^testing.T) {static_fixture(t, .Chromium)}

@(test)
exported_layouts_open_in_place_in_firefox :: proc(t: ^testing.T) {static_fixture(t, .Firefox)}

@(test)
exported_layouts_open_in_place_in_webkit :: proc(t: ^testing.T) {static_fixture(t, .WebKit)}

static_fixture :: proc(t: ^testing.T, engine: Engine) {
	testing.set_fail_timeout(t, engine_timeout(engine, 120 * time.Second))
	if !engine_enter(t, engine, "the static export fixture") {
		return
	}
	defer engine_leave(engine)
	root, error := os.make_directory_temp("", "saba-export-*", context.temp_allocator)
	if !testing.expect(t, error == nil, "could not make a directory for the export") {
		return
	}
	defer os.remove_all(root)
	logger := log.create_console_logger(.Error)
	defer log.destroy_console_logger(logger)
	exported: bool
	{
		context.logger = logger
		exported = export_layouts(t, root)
	}
	if exported {
		run_layouts_driver(t, engine, "static", root)
	}
}
