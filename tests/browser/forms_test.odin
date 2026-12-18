package saba_ui_test

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import actions "shared:saba/actions"
import application "shared:saba/application"
import server "shared:saba/core"

// What the driver's forms mode saw (tests/browser/driver/driver.mjs).
Forms_Report :: struct {
	script: struct {
		refused, invalid, url, saved, cleared, value, valid: string,
	},
	native: struct {
		status, redirect:                       int,
		refused, value, invalid, url, afterValue, busy: string,
		recoveryShown:                                 bool,
	},
}

Forms_Server :: struct {
	control: server.Server_Control,
	done:    bool,
	ok:      bool,
}

serve_forms :: proc(s: ^Forms_Server) {
	logger := log.create_console_logger(.Warning)
	defer log.destroy_console_logger(logger)
	context.logger = logger
	s.ok = application.serve(
		{
			server = {
				address = "127.0.0.1",
				workers = 1,
				control = &s.control,
				handler = proc(_: rawptr, _: ^server.Connection, request: ^server.Request) -> server.Response {
					return server.not_found(request)
				},
			},
			modules = {{directory = "tests/fixtures/ui", prefix = "/ui/"}},
			pages = {
				templates = {
					pages = {
						{
							path = "/notes",
							variants = {
								{
									language = "en",
									source_file = "tests/fixtures/ui/note.jsx",
									module_url = "/ui/note.js",
									recovery_label = "Reload",
								},
							},
						},
					},
				},
			},
			actions = {list = {actions.action("renameNote", rename_note)}},
		},
	)
	sync.atomic_store(&s.done, true)
}

@(test)
action_forms_in_chromium :: proc(t: ^testing.T) {forms_fixture(t, .Chromium)}

@(test)
action_forms_in_firefox :: proc(t: ^testing.T) {forms_fixture(t, .Firefox)}

@(test)
action_forms_in_webkit :: proc(t: ^testing.T) {forms_fixture(t, .WebKit)}

// A form whose action is a server action, sent with script and without.
forms_fixture :: proc(t: ^testing.T, engine: Engine) {
	testing.set_fail_timeout(t, engine_timeout(engine, 90 * time.Second))
	if !engine_enter(t, engine, "the action forms fixture") {
		return
	}
	defer engine_leave(engine)
	state: Forms_Server
	worker := thread.create_and_start_with_poly_data(&state, serve_forms)
	if !testing.expect(t, worker != nil, "could not start the forms fixture") {
		return
	}
	defer {
		server.stop_server(&state.control)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, state.ok, "Saba could not prepare or serve the forms fixture")
	}
	deadline := time.tick_add(time.tick_now(), 60 * time.Second)
	for !server.server_ready(&state.control) && !sync.atomic_load(&state.done) && time.tick_since(deadline) < 0 {
		time.sleep(time.Millisecond)
	}
	endpoint, ready := server.server_endpoint(&state.control)
	if !testing.expect(t, ready && endpoint.port > 0, "Saba did not publish the forms endpoint") {
		return
	}
	url := fmt.tprintf("http://127.0.0.1:%d/notes", endpoint.port)
	command := driver_command(engine, "forms", url, 30)
	if engine == .Chromium {
		with_browser := make([]string, len(command) + 1, context.temp_allocator)
		copy(with_browser, command)
		with_browser[len(command)] = chromium_path()
		command = with_browser
	}
	state_out, stdout, stderr, failure := os.process_exec({command = command}, context.temp_allocator)
	if !testing.expectf(t, failure == nil, "could not run the forms driver: %v", failure) {
		return
	}
	if state_out.exit_code == ENGINE_SKIP {
		log.infof("%s forms: %s", engine_name(engine), string(stdout))
		return
	}
	if !testing.expectf(
		t,
		state_out.success,
		"%s forms driver failed (exit %d):\n%s\n%s",
		engine_name(engine),
		state_out.exit_code,
		string(stdout),
		string(stderr),
	) {
		return
	}
	report: Forms_Report
	if !testing.expectf(
		t,
		json.unmarshal(stdout, &report, allocator = context.temp_allocator) == nil,
		"unreadable forms report: %s",
		string(stdout),
	) {
		return
	}
	name := engine_name(engine)
	// With script: answered in place, the page never leaves.
	testing.expectf(t, report.script.refused == "Give the note a title", "%s: script refusal %v", name, report.script)
	testing.expectf(t, report.script.invalid == "true" && report.script.url == "/notes", "%s: %v", name, report.script)
	testing.expectf(t, report.script.saved == "Plan!" && report.script.cleared == "", "%s: script save %v", name, report.script)
	testing.expectf(t, report.script.value == "" && report.script.valid == "", "%s: the saved form kept %v", name, report.script)
	// Without script: the page comes back filled in, then success goes back to it.
	testing.expectf(t, report.native.status == 422 && report.native.refused == "That title is taken", "%s: native refusal %v", name, report.native)
	testing.expectf(t, report.native.value == "taken <b>" && report.native.invalid == "true", "%s: native values %v", name, report.native)
	testing.expectf(t, report.native.redirect == 303 && report.native.url == "/notes", "%s: native save %v", name, report.native)
	testing.expectf(t, report.native.afterValue == "", "%s: native page after save %v", name, report.native)
	testing.expectf(t, report.native.busy == "" && !report.native.recoveryShown, "%s: the page told a reader without script to wait %v", name, report.native)
}
