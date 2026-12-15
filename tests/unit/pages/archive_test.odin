package saba_pages_test

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import compress "shared:async/compress"
import assets "shared:saba/assets"
import core "shared:saba/core"
import modules "shared:saba/modules"
import pages "shared:saba/pages"

Delivery_Fixture :: struct {
	directory, work: string,
	source:          string,
	mount:                    pages.Page_Mount,
}

delivery_write :: proc(path, text: string) {
	assert(os.write_entire_file(path, text) == nil)
}

delivery_page :: proc(label: string) -> string {
	return fmt.tprintf(
		"import {{extra}} from './data.js'; export const title = '%s'; export default function App() {{return <main><h1>%s</h1><output>{{extra()}}</output></main>}}",
		label,
		label,
	)
}

// One compiled page over a module mount.
delivery_fixture :: proc(label := "Alpha") -> Delivery_Fixture {
	directory, err := os.make_directory_temp("", "saba-delivery-test-*", context.allocator)
	assert(err == nil)
	fixture := Delivery_Fixture {
		directory = directory,
		work      = fmt.aprintf("%s/modules", directory),
	}
	assert(os.make_directory(fixture.work) == nil)
	delivery_write(fmt.tprintf("%s/page.jsx", fixture.work), delivery_page(label))
	delivery_write(fmt.tprintf("%s/data.js", fixture.work), "export const extra = () => 'ready'")
	// Owned storage: each case may edit its own page and variant.
	variants := make([]pages.Template_Variant, 1)
	variants[0] = {
		language       = "en",
		module_url     = "/ui/page.js",
		source_file    = fmt.aprintf("%s/page.jsx", fixture.work),
		recovery_label = "Reload",
	}
	compiled := make([]pages.Compiled_Page, 1)
	compiled[0] = {
		path     = "/",
		variants = variants,
	}
	fixture.source = variants[0].source_file
	fixture.mount = {
		templates = {pages = compiled},
	}
	return fixture
}

delivery_destroy :: proc(fixture: ^Delivery_Fixture) {
	delete(fixture.source)
	delete(fixture.mount.templates.pages[0].variants)
	delete(fixture.mount.templates.pages)
	os.remove_all(fixture.directory)
	delete(fixture.work)
	delete(fixture.directory)
}

delivery_prepare :: proc(
	fixture: Delivery_Fixture,
	allocator: mem.Allocator,
) -> (
	pages.Page_Cache,
	bool,
) {
	mods, ok := modules.prepare_module_mounts(
		{{directory = fixture.work, prefix = "/ui/", isolate_failures = fixture.mount.templates.isolate_page_failures}},
		allocator,
	)
	if !ok {
		return {}, false
	}
	return pages.prepare_pages(fixture.mount, false, allocator, mods)
}

delivery_get :: proc(
	cache: pages.Page_Cache,
	path: string,
	allocator: mem.Allocator,
	headers: []core.Header = nil,
) -> core.Response {
	request := core.Request {
		method    = "GET",
		path      = path,
		allocator = allocator,
		headers   = headers,
	}
	response, _ := pages.serve_build_asset(&request, cache)
	return response
}

Captured_Log :: struct {
	errors, warnings: int,
	text:             strings.Builder,
}

capture_logger :: proc(captured: ^Captured_Log) -> log.Logger {
	return {
		procedure = proc(
			data: rawptr,
			level: log.Level,
			text: string,
			options: log.Options,
			location := #caller_location,
		) {
			captured := cast(^Captured_Log)data
			if level >= .Error {
				captured.errors += 1
			} else if level >= .Warning {
				captured.warnings += 1
			}
			strings.write_string(&captured.text, text)
			strings.write_byte(&captured.text, '\n')
		},
		data = captured,
		lowest_level = .Debug,
	}
}

// Finding 1: the generation is named by what it serves, not by the process.
@(test)
build_identity_follows_content :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	first, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "first build failed") {
		return
	}
	// A second process, or a restart, over the same sources.
	second, again := delivery_prepare(fixture, allocator)
	if !testing.expect(t, again, "preparing the same content twice failed") {
		return
	}
	testing.expect_value(t, second.build.id, first.build.id)
	testing.expect_value(t, len(first.build.id), 32)
	html := string(first.build.documents["/"].variants["en"].body)
	testing.expect_value(t, string(second.build.documents["/"].variants["en"].body), html)
	testing.expect(t, strings.contains(html, fmt.tprintf(`data-generation="%s"`, first.build.id)))
	testing.expect(t, !strings.contains(html, "pending-"), "the document kept its build placeholder")
	entry := delivery_get(
		second,
		fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", first.build.id),
		allocator,
	)
	testing.expect_value(t, entry.status, core.HTTP_Status.OK)
	testing.expect(t, strings.contains(string(entry.body), first.build.id))
	testing.expect(t, !strings.contains(string(entry.body), "pending-"))
	// Another host with its own checkout path agrees.
	elsewhere := delivery_fixture()
	defer delivery_destroy(&elsewhere)
	remote, built := delivery_prepare(elsewhere, allocator)
	testing.expect(t, built)
	testing.expect_value(t, remote.build.id, first.build.id)
	testing.expect_value(t, string(remote.build.documents["/"].variants["en"].body), html)

	delivery_write(fmt.tprintf("%s/data.js", fixture.work), "export const extra = () => 'changed'")
	changed, published := delivery_prepare(fixture, allocator)
	if !testing.expect(t, published) {
		return
	}
	testing.expect(t, changed.build.id != first.build.id, "different bytes shared a generation")
	// One page: its entry holds the whole bundle. A build holds only itself.
	current := delivery_get(changed, fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", changed.build.id), allocator)
	testing.expect(t, strings.contains(string(current.body), "'changed'"))
	old := delivery_get(changed, fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", first.build.id), allocator)
	testing.expect_value(t, old.status, core.HTTP_Status.Not_Found)
	testing.expect_value(t, field(old, "Cache-Control"), "no-store")

	// Rolling back names the original generation again.
	delivery_write(fmt.tprintf("%s/data.js", fixture.work), "export const extra = () => 'ready'")
	restored, rolled_back := delivery_prepare(fixture, allocator)
	testing.expect(t, rolled_back)
	testing.expect_value(t, restored.build.id, first.build.id)
}

// Findings 4, 5 and 12: what a build asset response says about itself.
@(test)
build_responses_declare_type_and_cache_policy :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok) {
		return
	}
	hit := delivery_get(cache, fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", cache.build.id), allocator)
	testing.expect_value(t, hit.status, core.HTTP_Status.OK)
	testing.expect_value(t, field(hit, "X-Content-Type-Options"), "nosniff")
	testing.expect_value(t, field(hit, "Content-Type"), "text/javascript; charset=utf-8")
	// HEAD describes the same representation without a body to send.
	head_request := core.Request {
		method    = "HEAD",
		path      = fmt.tprintf("/__saba/build/%s/entry-0-0.mjs", cache.build.id),
		allocator = allocator,
	}
	head, head_matched := pages.serve_build_asset(&head_request, cache)
	testing.expect(t, head_matched)
	testing.expect_value(t, head.status, core.HTTP_Status.OK)
	testing.expect_value(t, field(head, "ETag"), field(hit, "ETag"))
	testing.expect_value(t, field(head, "Cache-Control"), "public, max-age=31536000, immutable")
	for path in ([]string {
			"/__saba/build/0123456789abcdef0123456789abcdef/ui/data.js",
			fmt.tprintf("/__saba/build/%s/ui/missing.js", cache.build.id),
			fmt.tprintf("/__saba/build/%s/ui/%%2e%%2e/data.js/", cache.build.id),
		}) {
		miss := delivery_get(cache, path, allocator)
		testing.expect_value(t, miss.status, core.HTTP_Status.Not_Found)
		testing.expect_value(t, field(miss, "Cache-Control"), "no-store")
		testing.expect_value(t, field(miss, "X-Content-Type-Options"), "nosniff")
	}
	request := core.Request {
		method    = "GET",
		path      = "/",
		allocator = allocator,
	}
	document, matched := pages.serve_prepared_pages(&request, cache, false)
	testing.expect(t, matched && document.status == .OK)
	testing.expect_value(t, field(document, "X-Content-Type-Options"), "nosniff")

	testing.expect_value(t, pages.build_content_type("/ui/data.js"), "text/javascript; charset=utf-8")
	testing.expect_value(t, pages.build_content_type("/ui/.saba-view-0-0.js"), "text/javascript; charset=utf-8")
	testing.expect_value(t, pages.build_content_type("/ui/copy.json"), "application/json")
	testing.expect_value(t, pages.build_content_type("/ui/theme.css"), "text/css; charset=utf-8")

	// A JSON module is linked as data, not parsed as a script.
	linker := pages.Module_Linker {
		input     = make(map[string]string, allocator),
		output    = make(map[string]string, allocator),
		allocator = allocator,
	}
	linker.input["/ui/a.js"] = `import copy from './copy.json' with {type: 'json'}; export default copy`
	linker.input["/ui/copy.json"] = `{"title": "Welcome"}`
	if testing.expect(t, pages.link_module(&linker, "/ui/a.js"), "a JSON module import did not link") {
		testing.expect_value(t, linker.output["/ui/copy.json"], `{"title": "Welcome"}`)
		testing.expect(t, strings.contains(linker.output["/ui/a.js"], `"/ui/copy.json" with {type: 'json'}`))
	}
}

// Finding 6: every refusal says why.
@(test)
refused_builds_name_their_reason :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	Case :: struct {
		name:   string,
		change: proc(fixture: ^Delivery_Fixture),
		expect: string,
	}
	for item in ([]Case {
			{"path", proc(f: ^Delivery_Fixture) {f.mount.templates.pages[0].path = "items/"}, "Invalid compiled page path"},
			{"parameter", proc(f: ^Delivery_Fixture) {f.mount.templates.pages[0].path = "/[1d]"}, "Invalid route parameters"},
			{
				"label",
				proc(f: ^Delivery_Fixture) {f.mount.templates.pages[0].variants[0].recovery_label = ""},
				"no recovery label",
			},
			{
				"language",
				proc(f: ^Delivery_Fixture) {f.mount.templates.pages[0].variants[0].language = ""},
				"has no language",
			},
			{
				"module",
				proc(f: ^Delivery_Fixture) {f.mount.templates.pages[0].variants[0].module_url = "ui/page.js"},
				"must be a root-absolute .js path",
			},
			{
				"vary",
				proc(f: ^Delivery_Fixture) {
					f.mount.templates.pages[0].revalidate = true
					f.mount.templates.pages[0].language = proc(_: rawptr, _: ^core.Request) -> string {return "en"}
				},
				"requires Vary",
			},
			{
				"limit",
				proc(f: ^Delivery_Fixture) {f.mount.limits = {max_file_bytes = 16}},
				"limit 16 bytes",
			},
			{
				"total",
				proc(f: ^Delivery_Fixture) {f.mount.limits = {max_total_bytes = 64}},
				"exceed the limit of 64 bytes",
			},
		}) {
		fixture := delivery_fixture()
		defer delivery_destroy(&fixture)
		item.change(&fixture)
		captured: Captured_Log
		defer strings.builder_destroy(&captured.text)
		ok: bool
		{
			context.logger = capture_logger(&captured)
			_, ok = delivery_prepare(fixture, allocator)
		}
		testing.expectf(t, !ok, "%s: an invalid build was published", item.name)
		testing.expectf(t, captured.errors > 0, "%s: the build was refused without an error", item.name)
		testing.expectf(
			t,
			strings.contains(strings.to_string(captured.text), item.expect),
			"%s: expected %q in %q",
			item.name,
			item.expect,
			strings.to_string(captured.text),
		)
	}
}

// Finding 7: module and page preparation is bounded like asset preparation.
@(test)
module_and_page_preparation_is_bounded :: proc(t: ^testing.T) {
	directory, err := os.make_directory_temp("", "saba-limits-test-*", context.allocator)
	assert(err == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	assert(os.make_directory(fmt.tprintf("%s/server", directory)) == nil)
	assert(os.make_directory(fmt.tprintf("%s/tools", directory)) == nil)
	delivery_write(fmt.tprintf("%s/a.js", directory), "export const a = 1")
	delivery_write(fmt.tprintf("%s/view.jsx", directory), "export default () => <b>ok</b>")
	delivery_write(fmt.tprintf("%s/server/secrets.js", directory), "export const key = 'server only'")
	delivery_write(fmt.tprintf("%s/tools/build.jsx", directory), "export default () => <i>tool</i>")
	delivery_write(fmt.tprintf("%s/tools/kept.js", directory), "export const kept = 1")

	all, ok := modules.prepare_module_mounts({{directory = directory, prefix = "/m/"}}, allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(all[0].files), 5)

	chosen, selected := modules.prepare_module_mounts(
		{{directory = directory, prefix = "/m/", exclude = {"server", "/tools/build.jsx"}}},
		allocator,
	)
	if testing.expect(t, selected) {
		testing.expect_value(t, len(chosen[0].files), 3)
		testing.expect(t, "server/secrets.js" not_in chosen[0].files)
		testing.expect(t, "tools/build.js" not_in chosen[0].files)
		testing.expect(t, "tools/kept.js" in chosen[0].files)
	}

	captured: Captured_Log
	defer strings.builder_destroy(&captured.text)
	for item in ([]struct {
			limits: assets.Asset_Limits,
			expect: string,
		} {
			{{max_files = 4}, "limit of 4 files"},
			{{max_entries = 3}, "limit of 3 entries"},
			{{max_file_bytes = 20}, "limit of 20 bytes"},
			{{max_total_bytes = 40}, "limit of 40 retained bytes"},
			{{max_mounts = -1}, "limits are invalid"},
		}) {
		strings.builder_reset(&captured.text)
		captured.errors = 0
		refused: bool
		{
			context.logger = capture_logger(&captured)
			_, refused = modules.prepare_module_mounts(
				{{directory = directory, prefix = "/m/"}},
				allocator,
				item.limits,
			)
		}
		testing.expectf(t, !refused, "module mounts ignored %v", item.limits)
		testing.expectf(
			t,
			strings.contains(strings.to_string(captured.text), item.expect),
			"expected %q in %q",
			item.expect,
			strings.to_string(captured.text),
		)
	}

	// Legacy page mounts: the shell and the number of routes are bounded too.
	shell := fmt.tprintf("%s/shell.html", directory)
	delivery_write(shell, "<html><head></head><body><!--saba:page--></body></html>")
	mount := pages.Page_Mount {
		directory     = directory,
		shell         = shell,
		module_prefix = "/m/",
	}
	_, plain := pages.prepare_pages(mount, false, allocator, all)
	testing.expect(t, plain)
	for item in ([]struct {
			limits: assets.Asset_Limits,
			expect: string,
		} {
			{{max_files = 1}, "limit of 1 pages"},
			{{max_file_bytes = 8}, "limit 8 bytes"},
			{{max_total_bytes = 60}, "limit of 60 bytes"},
		}) {
		strings.builder_reset(&captured.text)
		mount.limits = item.limits
		bounded: bool
		{
			context.logger = capture_logger(&captured)
			_, bounded = pages.prepare_pages(mount, false, allocator)
		}
		testing.expectf(t, !bounded, "page preparation ignored %v", item.limits)
		testing.expectf(
			t,
			strings.contains(strings.to_string(captured.text), item.expect),
			"expected %q in %q",
			item.expect,
			strings.to_string(captured.text),
		)
	}
}

