package saba_pages_test

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import core "shared:saba/core"
import pages "shared:saba/pages"

@(private = "file")
Captured :: struct {
	reports: [dynamic]pages.Client_Error,
}

@(private = "file")
report_request :: proc(body: string, allocator: mem.Allocator) -> core.Request {
	headers := make([]core.Header, 1, allocator)
	headers[0] = {"User-Agent", "Test\nBrowser"}
	return {
		method = "POST",
		path = pages.ERROR_REPORT_PATH,
		body = transmute([]u8)body,
		headers = headers,
		allocator = allocator,
	}
}

// The position in code where text starts, one-based as a browser writes it.
@(private = "file")
position_of :: proc(code, text: string) -> (line, column: int) {
	at := strings.index(code, text)
	assert(at >= 0)
	line = strings.count(code[:at], "\n") + 1
	column = at - (strings.last_index(code[:at], "\n") + 1) + 1
	return
}

// A browser's stack names the generation's files. The server reads each frame
// back to the JSX or JavaScript the application wrote, in Chrome's and
// Firefox's formats, and leaves frames it holds no map for as written.
@(test)
error_reports_read_stacks_back_to_the_sources :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {explode} from './boom.js';\nexport const extra = () => explode() && 'ready'",
	)
	delivery_write(fmt.tprintf("%s/boom.jsx", fixture.work), "export function explode() {\n  if (globalThis.never) return <b>x</b>;\n  throw new Error('boom-marker');\n}")
	captured: Captured
	fixture.mount.templates.client_errors = {
		on_report = proc(data: rawptr, report: ^pages.Client_Error) {
			captured := (^Captured)(data)
			copy := report^
			copy.stack = strings.clone(report.stack)
			copy.message = strings.clone(report.message)
			copy.user_agent = strings.clone(report.user_agent)
			append(&captured.reports, copy)
		},
		data = &captured,
	}
	defer {
		for report in captured.reports {
			delete(report.stack); delete(report.message); delete(report.user_agent)
		}
		delete(captured.reports)
	}
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	document := string(cache.build.documents["/"].variants["en"].body)
	testing.expect(t, strings.contains(document, " data-saba-report>"), "the page does not report its errors")
	url := fmt.tprintf("http://127.0.0.1:8080/__saba/build/%s/entry-0-0.mjs", cache.build.id)
	line, column := position_of(string(cache.build.files[fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", cache.build.id)].body), "boom-marker")
	stack := fmt.tprintf(
		"Error: boom-marker\n    at explode (%s:%d:%d)\n    at https://cdn.example.com/x.js:1:2\nexplode@%s:%d:%d\n",
		url, line, column, url, line, column,
	)
	body := fmt.tprintf(
		`{{"generation":"%s","route":"/","page":"/","kind":"error","message":"boom-marker forged","stack":%q}}`,
		cache.build.id,
		stack,
	)
	request := report_request(body, allocator)
	response := pages.serve_error_report(&request, cache)
	testing.expect_value(t, response.status, core.HTTP_Status.No_Content)
	if !testing.expect_value(t, len(captured.reports), 1) {
		return
	}
	report := captured.reports[0]
	testing.expect(t, report.symbolized)
	testing.expectf(t, strings.count(report.stack, "ui/boom.jsx:3:") == 2, "the frames were not read back: %s", report.stack)
	testing.expect(t, strings.contains(report.stack, "https://cdn.example.com/x.js:1:2"), "a frame outside the build changed")
	testing.expect(t, !strings.contains(report.stack, "entry-0-0.mjs"), "a frame kept its bundle position")
	testing.expect_value(t, report.message, "boom-marker forged")
	testing.expect_value(t, report.user_agent, "Test Browser")

	// A report from another generation is logged as the browser wrote it.
	old := strings.concatenate({`{"generation":"0123","stack":`, fmt.tprintf("%q", stack), `}`}, allocator)
	request = report_request(old, allocator)
	_ = pages.serve_error_report(&request, cache)
	if testing.expect_value(t, len(captured.reports), 2) {
		testing.expect(t, !captured.reports[1].symbolized && strings.contains(captured.reports[1].stack, "entry-0-0.mjs"))
	}

	request = report_request(strings.repeat("x", pages.ERROR_REPORT_MAX_BYTES + 1, allocator), allocator)
	testing.expect_value(t, pages.serve_error_report(&request, cache).status, core.HTTP_Status.Content_Too_Large)
	request = report_request("{not json", allocator)
	testing.expect_value(t, pages.serve_error_report(&request, cache).status, core.HTTP_Status.Bad_Request)

	fixture.mount.templates.client_errors = {disabled = true}
	quiet, quiet_ok := delivery_prepare(fixture, allocator)
	if testing.expect(t, quiet_ok) {
		testing.expect(t, !strings.contains(string(quiet.build.documents["/"].variants["en"].body), "data-saba-report"))
		request = report_request(body, allocator)
		testing.expect_value(t, pages.serve_error_report(&request, quiet).status, core.HTTP_Status.Not_Found)
	}
}
