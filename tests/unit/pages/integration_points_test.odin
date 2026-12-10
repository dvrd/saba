package saba_pages_test

import "core:fmt"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import core "shared:saba/core"
import pages "shared:saba/pages"

@(private = "file")
document :: proc(cache: pages.Page_Cache, pattern: string, allocator: mem.Allocator) -> core.Response {
	request := core.Request {
		method    = "GET",
		path      = pattern,
		allocator = allocator,
	}
	return pages.serve_document(&request, cache.build.documents[pattern])
}

@(private = "file")
linked_contains :: proc(cache: pages.Page_Cache, text: string) -> bool {
	for _, rep in cache.build.files {
		if strings.contains(string(rep.body), text) {
			return true
		}
	}
	return false
}

// The build, page and variant heads land in that order, after the title and
// before Saba's preloads. Variant data is embedded as inert JSON.
@(test)
head_and_data_are_declared_per_page :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	fixture.mount.templates.head = `<link rel="stylesheet" href="/app.css">`
	fixture.mount.templates.pages[0].head = `<meta name="color-scheme" content="light dark">`
	fixture.mount.templates.pages[0].variants[0].head = `<script>document.documentElement.dataset.theme='x'</script>`
	fixture.mount.templates.pages[0].variants[0].data = `{"greeting":"</script><b>hola</b>","n":[1,2]}`
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	body := string(document(cache, "/", allocator).body)
	title := strings.index(body, "</title>")
	css := strings.index(body, `<link rel="stylesheet" href="/app.css">`)
	scheme := strings.index(body, `<meta name="color-scheme"`)
	script := strings.index(body, `<script>document.documentElement`)
	preload := strings.index(body, `rel="modulepreload"`)
	testing.expectf(
		t,
		title >= 0 && title < css && css < scheme && scheme < script && script < preload,
		"head order is wrong: %s",
		body,
	)
	testing.expect(
		t,
		strings.contains(body, `<script type="application/json" data-saba-data>{"greeting":"\u003c/script>\u003cb>hola\u003c/b>","n":[1,2]}</script>`),
		"data was not embedded with < escaped",
	)
	testing.expect_value(t, strings.count(body, "</script>"), 3)
	testing.expect(t, strings.contains(body, `data-saba-pending aria-busy="true"`), "#app is announced as busy")

	fixture.mount.templates.pages[0].host = .Body
	hosted, hosted_ok := delivery_prepare(fixture, allocator)
	if testing.expect(t, hosted_ok) {
		hosted_body := string(document(hosted, "/", allocator).body)
		testing.expect(t, strings.contains(hosted_body, `<body data-saba-host data-saba-pending data-generation=`), "body was announced as busy around its recovery link")
	}
	fixture.mount.templates.pages[0].host = .Element

	logger := context.logger
	context.logger = log.nil_logger() // Each refusal is reported.
	for refused in ([]string{"<title>x</title>", "<BASE href=/>", `<meta charset="latin1">`, "</head><body>"}) {
		bad := fixture
		bad.mount.templates.head = refused
		_, prepared := delivery_prepare(bad, allocator)
		testing.expectf(t, !prepared, "head %q was accepted", refused)
	}
	bad := fixture
	bad.mount.templates.head = strings.repeat("x", pages.HEAD_MAX_BYTES + 1, allocator)
	_, prepared := delivery_prepare(bad, allocator)
	testing.expect(t, !prepared, "an oversized head was accepted")
	for invalid in ([]string{`{"open":`, `{"a":1} {"b":2}`, `{"a":1}x`}) {
		fixture.mount.templates.pages[0].variants[0].data = invalid
		_, prepared = delivery_prepare(fixture, allocator)
		testing.expectf(t, !prepared, "invalid JSON data %q was accepted", invalid)
	}
	context.logger = logger
	for valid in ([]string{`["a","b"]`, `"hola"`, `3`, `true`}) {
		fixture.mount.templates.pages[0].variants[0].data = valid
		_, prepared = delivery_prepare(fixture, allocator)
		testing.expectf(t, prepared, "valid JSON data %q was refused", valid)
	}
}

// A prefix alias rewrites a bare specifier; an import that resolves under a
// same-origin external stays as written and is neither bundled nor preloaded.
@(test)
same_origin_externals_and_prefix_aliases :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {shell} from '@app/shell.js'; import {util} from '@ui/util.js'; export const extra = () => shell + util",
	)
	delivery_write(fmt.tprintf("%s/util.js", fixture.work), "export const util = 'u'")
	aliases := make(map[string]string, allocator)
	aliases["@app/"] = "/__mesa/"
	aliases["@ui/"] = "/ui/"
	aliases["@ui/util.js"] = "./util.js"
	fixture.mount.templates.aliases = aliases
	fixture.mount.templates.externals = {"/__mesa/"}
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	testing.expect(t, linked_contains(cache, `from "/__mesa/shell.js"`), "the external import was rewritten")
	body := string(document(cache, "/", allocator).body)
	testing.expect(t, !strings.contains(body, "/__mesa/"), "a same-origin external was preloaded")
	testing.expect(t, strings.contains(body, "/ui/util.js"), "an exact alias did not win over its prefix")

	// An external covering the page's own directory never claims the view the
	// build generates there.
	fixture.mount.templates.externals = {"/__mesa/", "/ui/"}
	delivery_write(fmt.tprintf("%s/data.js", fixture.work), "import {shell} from '@app/shell.js'; export const extra = () => shell")
	covered, covered_ok := delivery_prepare(fixture, allocator)
	if testing.expect(t, covered_ok, "prepare with /ui/ external failed") {
		testing.expect(t, !linked_contains(covered, `from "/ui/.saba-view-`), "the generated view was left external")
		testing.expect(t, linked_contains(covered, `from "/ui/data.js"`), "a /ui/ application import was bundled")
	}

	context.logger = log.nil_logger()
	for refused in ([]string{"__mesa/", "//cdn.example.com/", "/__saba/dom.js", "/x?y"}) {
		bad := fixture
		bad.mount.templates.externals = {refused}
		_, prepared := delivery_prepare(bad, allocator)
		testing.expectf(t, !prepared, "external %q was accepted", refused)
	}
	fixture.mount.templates.externals = nil
	_, prepared := delivery_prepare(fixture, allocator)
	testing.expect(t, !prepared, "an unlisted /__mesa/ import linked")
}

// With isolation one broken page answers 503 and the others serve. Without it
// the build fails, as before. A configuration error fails either way.
@(test)
a_broken_page_answers_503_on_its_own :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	original := fixture.mount.templates.pages
	defer fixture.mount.templates.pages = original
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	broken_source := fmt.aprintf("%s/broken.jsx", fixture.work, allocator = allocator)
	delivery_write(broken_source, "import {extra} from './data.js'; export const title = 'B'; export default function B() {return <main><h1>B</main>}")
	delivery_write(fmt.tprintf("%s/only-broken.js", fixture.work), "export const only = 1")
	routes := make([]pages.Compiled_Page, 2, allocator)
	routes[0] = fixture.mount.templates.pages[0]
	broken_variants := make([]pages.Template_Variant, 1, allocator)
	broken_variants[0] = {
		language       = "en",
		module_url     = "/ui/broken.js",
		source_file    = broken_source,
		recovery_label = "Reload",
	}
	routes[1] = {
		path      = "/broken",
		variants  = broken_variants,
		authorize = proc(_: rawptr, request: ^core.Request) -> (core.Response, bool) {
			if core.header_value(request, "Cookie") == "" {
				return core.make_response(request, .Unauthorized), false
			}
			return {}, true
		},
	}
	fixture.mount.templates.pages = routes

	logger := context.logger
	context.logger = log.nil_logger() // The broken page is reported.
	_, strict := delivery_prepare(fixture, allocator)
	fixture.mount.templates.isolate_page_failures = true
	cache, ok := delivery_prepare(fixture, allocator)
	context.logger = logger
	testing.expect(t, !strict, "a broken page prepared without isolation")
	if !testing.expect(t, ok, "isolation did not keep the build") {
		return
	}
	testing.expect_value(t, document(cache, "/", allocator).status, core.HTTP_Status.OK)
	request := core.Request {
		method    = "GET",
		path      = "/broken",
		allocator = allocator,
	}
	denied := pages.serve_document(&request, cache.build.documents["/broken"])
	testing.expect_value(t, denied.status, core.HTTP_Status.Unauthorized)
	request.headers = {{"Cookie", "a"}}
	reply := pages.serve_document(&request, cache.build.documents["/broken"])
	testing.expect_value(t, reply.status, core.HTTP_Status.Service_Unavailable)
	testing.expect_value(t, field(reply, "Cache-Control"), "no-store")
	testing.expect_value(t, field(reply, "Retry-After"), "60")
	for key in cache.build.files {
		testing.expectf(t, !strings.contains(key, "entry-1-0") && !strings.contains(key, "saba-view-1-0"), "the failed page left %s", key)
	}

	// Fixing the page names a new generation.
	delivery_write(broken_source, "import {extra} from './data.js'; export const title = 'B'; export default function B() {return <main><h1>B</h1></main>}")
	fixed, fixed_ok := delivery_prepare(fixture, allocator)
	testing.expect(t, fixed_ok && fixed.build.id != cache.build.id && !fixed.build.documents["/broken"].failed)

	// A configuration error is still fatal.
	context.logger = log.nil_logger()
	routes[1].variants[0].recovery_label = ""
	_, configured := delivery_prepare(fixture, allocator)
	testing.expect(t, !configured, "a configuration error was isolated")
}

// With source_maps a release names a map for the page and each JSX module, and
// the map carries the JSX source. Plain JavaScript gets none.
@(test)
source_maps_ship_with_the_generation :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {Badge} from './badge.js'; export const extra = () => 'ready'; export {Badge}",
	)
	delivery_write(fmt.tprintf("%s/badge.jsx", fixture.work), "export function Badge() {\n  return <b>badge</b>;\n}")
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	for key, rep in cache.build.files {
		if !strings.contains(key, cache.build.id) {
			continue
		}
		testing.expectf(t, !strings.has_suffix(key, ".map") && !strings.contains(string(rep.body), "sourceMappingURL"), "%s has a map without source_maps", key)
	}

	fixture.mount.templates.source_maps = true
	mapped, mapped_ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, mapped_ok, "prepare with maps failed") {
		return
	}
	testing.expect(t, mapped.build.id != cache.build.id)
	found := map[string]bool{}
	defer delete(found)
	for key, rep in mapped.build.files {
		// The archive also holds the generation prepared above.
		if !strings.contains(key, mapped.build.id) {
			continue
		}
		body := string(rep.body)
		switch {
		case strings.has_suffix(key, ".saba-view-0-0.js"):
			testing.expect(t, strings.has_suffix(body, "\n//# sourceMappingURL=.saba-view-0-0.js.map\n"))
			found["view"] = true
		case strings.has_suffix(key, ".saba-view-0-0.js.map"):
			testing.expect(t, strings.contains(body, `"sources":["page.jsx"]`) && strings.contains(body, "export default function App"))
			found["view map"] = true
		case strings.has_suffix(key, "/badge.js"):
			testing.expect(t, strings.has_suffix(body, "\n//# sourceMappingURL=badge.js.map\n"))
			found["badge"] = true
		case strings.has_suffix(key, "/badge.js.map"):
			testing.expect(t, strings.contains(body, `"sources":["badge.jsx"]`) && strings.contains(body, "return <b>badge</b>"))
			testing.expect_value(t, rep.content_type, "application/json")
			found["badge map"] = true
		case strings.has_suffix(key, "/data.js"):
			testing.expect(t, !strings.contains(body, "sourceMappingURL"), "plain JavaScript got a map")
		}
	}
	testing.expectf(t, len(found) == 4, "missing maps: %v", found)
}
