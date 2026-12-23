package saba_pages_test

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import assets "shared:saba/assets"
import core "shared:saba/core"
import pages "shared:saba/pages"

DESK :: `import { Page, currentPath } from "saba";
export default function Desk(props) {
  return <div class="desk"><nav aria-label="Modules">{props.data?.team}<a href="/">Home</a><output>{currentPath()}</output></nav><main><Page /></main></div>;
}`

layout_page :: proc(title: string) -> string {
	return fmt.tprintf(
		"export const title = '%s'; export default function App(props) {{ return <section><h1>%s</h1><p>{{props.params.id}}</p></section> }}",
		title,
		title,
	)
}

layout_variants :: proc(title: string, allocator: mem.Allocator) -> []pages.Template_Variant {
	variants := make([]pages.Template_Variant, 1, allocator)
	name := strings.to_lower(title, context.temp_allocator)
	variants[0] = {
		language       = "en",
		module_url     = fmt.aprintf("/ui/%s.js", name, allocator = allocator),
		source         = strings.clone(layout_page(title), allocator),
		recovery_label = "Reload",
	}
	return variants
}

// Three pages in the desk and one outside it.
desk_mount :: proc(allocator: mem.Allocator) -> pages.Page_Mount {
	context.allocator = allocator
	layouts := make([]pages.Page_Layout, 1)
	layouts[0] = {
		name     = "desk",
		variants = slice.clone([]pages.Layout_Variant{{module_url = "/ui/desk.js", source = DESK, data = `{"team":"<Red>"}`}}),
		head     = `<link rel="stylesheet" href="/desk.css">`,
	}
	compiled := make([]pages.Compiled_Page, 4)
	compiled[0] = {path = "/", layout = "desk", variants = layout_variants("Home", allocator)}
	compiled[1] = {path = "/items/[id]", layout = "desk", variants = layout_variants("Item", allocator)}
	compiled[2] = {path = "/items/new", variants = layout_variants("New", allocator)}
	compiled[3] = {path = "/docs/[...rest]", layout = "desk", variants = layout_variants("Docs", allocator)}
	return {templates = {pages = compiled, layouts = layouts}}
}

layout_get :: proc(cache: pages.Page_Cache, path: string, allocator: mem.Allocator, headers: ..core.Header) -> core.Response {
	request := core.Request {
		method    = .GET,
		path      = path,
		headers   = slice.clone(headers, allocator),
		allocator = allocator,
	}
	response, _ := pages.serve_prepared_pages(&request, cache, false)
	return response
}

// The fields a description always has, and those only some do.
Description :: struct {
	generation, layout, route, language, entry, title: string,
	frame:   int,
	preload: []string,
	starts:  []string,
	params:  map[string]string,
	data:    json.Value,
}

describe :: proc(t: ^testing.T, cache: pages.Page_Cache, path: string, allocator: mem.Allocator, loc := #caller_location) -> Description {
	reply := layout_get(cache, path, allocator, {"Saba-Navigate", "1"})
	testing.expect_value(t, reply.status, core.HTTP_Status.OK, loc)
	testing.expect_value(t, field(reply, "Content-Type"), "application/json; charset=utf-8", loc)
	page: Description
	testing.expectf(t, json.unmarshal(reply.body, &page, allocator = allocator) == nil, "%s", string(reply.body), loc = loc)
	return page
}

// The served document holds the layout with the page in it; the layout's code
// is one file its pages share, and every static file is preloaded.
@(test)
a_layout_is_served_around_its_pages :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	mount.templates.head = `<meta name="app">`
	mount.templates.pages[1].head = `<meta name="item">`
	context.logger = log.nil_logger() // the differing heads are warned about
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, ok) {
		return
	}
	home := string(layout_get(cache, "/", allocator).body)
	item := string(layout_get(cache, "/items/7", allocator).body)
	testing.expectf(t, strings.contains(home, `<div id="app" data-saba-host `) && strings.contains(home, `class="desk"`), "%s", home)
	testing.expectf(t, strings.contains(home, "<!--saba-page--><section "), "%s", home)
	testing.expectf(t, strings.contains(home, "</section><!--/saba-page--></main>"), "%s", home)
	testing.expect(t, strings.contains(home, "<title>Home</title>") && strings.contains(item, "<title>Item</title>"))
	testing.expect(t, strings.contains(home, `<script type="application/json" data-saba-layout-data>{"team":"\u003cRed>"}</script>`))
	build_head, desk_head, item_head := strings.index(item, `<meta name="app">`), strings.index(item, "/desk.css"), strings.index(item, `<meta name="item">`)
	testing.expect(t, build_head > 0 && build_head < desk_head && desk_head < item_head, "head order is build, layout, page")
	testing.expect(t, !strings.contains(home, "<style") && !strings.contains(home, " style="))

	// Desk's own markup is in one file, and it is not any page's entry.
	holders := 0
	for path, file in cache.build.files {
		if strings.contains(string(file.body), `"aria-label"`) || strings.contains(string(file.body), "Modules") {
			holders += 1
			testing.expectf(t, strings.contains(path, "/chunk-"), "the layout is in %s", path)
			testing.expectf(t, strings.contains(home, path) && strings.contains(item, path), "%s is not preloaded", path)
		}
	}
	testing.expect_value(t, holders, 1)
}

// A move asks the page's own route. The answer is the page's description, is
// never stored, and the document keeps its validator.
@(test)
a_move_is_answered_with_a_description :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	mount.templates.pages[1].variants[0].data = `{"texts":{"save":"</script>"}}`
	mount.templates.pages[1].starts = proc(_: rawptr, request: ^core.Request) -> []string {
		starts := []string{fmt.aprintf("/api/items/%s", request.path_parameters[0].value, allocator = request.allocator), "https://elsewhere.example/"}
		return slice.clone(starts, request.allocator)
	}
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, ok) {
		return
	}
	home := describe(t, cache, "/", allocator)
	context.logger = log.nil_logger() // the refused start is logged
	item := describe(t, cache, `/items/a%22b`, allocator)
	testing.expect_value(t, item.generation, cache.build.id)
	testing.expect_value(t, item.layout, "desk")
	testing.expect(t, item.frame == home.frame)
	testing.expect(t, item.route == "/items/:id" && item.language == "en" && item.title == "Item")
	testing.expect_value(t, item.params["id"], `a"b`)
	testing.expect(t, len(item.starts) == 1 && item.starts[0] == `/api/items/a"b` || len(item.starts) == 0)
	testing.expect_value(t, describe(t, cache, "/items/7", allocator).starts[0], "/api/items/7")
	texts := item.data.(json.Object)["texts"].(json.Object)
	testing.expect_value(t, texts["save"].(json.String), "</script>")
	testing.expect(t, item.entry in cache.build.files && len(item.preload) > 0)
	for file in item.preload {
		testing.expectf(t, file in cache.build.files, "%s is not a file of the build", file)
	}
	document := layout_get(cache, "/items/7", allocator)
	testing.expect(t, strings.contains(string(document.body), item.entry))

	answer := layout_get(cache, "/", allocator, {"Saba-Navigate", "1"})
	testing.expect_value(t, field(answer, "Cache-Control"), "no-store")
	testing.expect(t, strings.contains(field(answer, "Vary"), "Saba-Navigate") && field(answer, "ETag") == "")
	page := layout_get(cache, "/", allocator)
	testing.expect_value(t, field(page, "Cache-Control"), "no-cache")
	testing.expect(t, field(page, "ETag") != "" && strings.contains(field(page, "Vary"), "Saba-Navigate"))
	unchanged := layout_get(cache, "/", allocator, {"If-None-Match", field(page, "ETag")})
	testing.expect_value(t, unchanged.status, core.HTTP_Status.Not_Modified)

	// A page outside every layout answers its document either way.
	outside := layout_get(cache, "/items/new", allocator, {"Saba-Navigate", "1"})
	testing.expect(t, strings.has_prefix(string(outside.body), "<!doctype html>"))
	testing.expect(t, !strings.contains(field(outside, "Vary"), "Saba-Navigate"))
}

@(test)
a_move_runs_the_routes_authorize_and_language :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	page := &mount.templates.pages[0]
	spanish := layout_variants("Inicio", allocator)[0]
	spanish.language = "es"
	page.variants = slice.concatenate([][]pages.Template_Variant{page.variants, {spanish}}, allocator)
	page.vary = "Accept-Language"
	page.language = proc(_: rawptr, request: ^core.Request) -> string {return core.header_value(request, "Accept-Language")}
	page.authorize = proc(_: rawptr, request: ^core.Request) -> (core.Response, bool) {
		if core.header_value(request, "Cookie") == "" {
			return core.make_response(request, .See_Other, {{"Location", "/login"}}), false
		}
		return {}, true
	}
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, ok) {
		return
	}
	refused := layout_get(cache, "/", allocator, {"Saba-Navigate", "1"})
	testing.expect(t, refused.status == .See_Other && field(refused, "Location") == "/login")
	english := layout_get(cache, "/", allocator, {"Saba-Navigate", "1"}, {"Cookie", "a"})
	other := layout_get(cache, "/", allocator, {"Saba-Navigate", "1"}, {"Cookie", "a"}, {"Accept-Language", "es"})
	testing.expect_value(t, field(english, "Cache-Control"), "private, no-store")
	testing.expect_value(t, field(english, "Vary"), "Accept-Language, Saba-Navigate")
	testing.expect(t, strings.contains(string(english.body), `"title":"Home"`) && strings.contains(string(other.body), `"title":"Inicio"`))
	// The language is on the html element, so a page in another opens as a document.
	a, b: Description
	testing.expect(t, json.unmarshal(english.body, &a, allocator = allocator) == nil && json.unmarshal(other.body, &b, allocator = allocator) == nil)
	testing.expect(t, a.frame != b.frame)
}

@(test)
legacy_pages_share_a_layout :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	files := []assets.Embedded_File {
		{"index.jsx", transmute([]u8)layout_page("Home")},
		{"items/[id].jsx", transmute([]u8)layout_page("Item")},
	}
	mount := pages.Page_Mount {
		files         = files,
		module_prefix = "/m/",
		shell_source  = `<!doctype html><html><head><title>x</title></head><body><div id="app"></div><!--saba:page--></body></html>`,
		layout        = "desk",
		templates     = {layouts = desk_mount(allocator).templates.layouts},
	}
	cache, ok := legacy_build(mount, false, allocator)
	if !testing.expect(t, ok) {
		return
	}
	html := string(layout_get(cache, "/", allocator).body)
	testing.expectf(t, strings.index(html, "/desk.css") < strings.index(html, "</head>") && strings.contains(html, "/desk.css"), "%s", html)
	testing.expectf(t, strings.contains(html, "data-saba-layout-data") && strings.contains(html, "data-saba-page"), "%s", html)
	home, item := describe(t, cache, "/", allocator), describe(t, cache, "/items/7", allocator)
	testing.expect(t, home.frame == item.frame && item.route == "/items/:id" && item.params["id"] == "7")
	// The module names the title, so the server does not.
	testing.expect_value(t, item.title, "")
	testing.expect(t, item.entry in cache.build.files)

	mount.layout = "other"
	context.logger = log.nil_logger()
	_, ok = legacy_build(mount, false, allocator)
	testing.expect(t, !ok, "a legacy mount named an unknown layout")
}

@(test)
layouts_refuse_what_they_cannot_serve :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	captured: Captured_Log
	captured.text = strings.builder_make(allocator)
	outer := context.logger
	Case :: struct {
		change: proc(mount: ^pages.Page_Mount),
		reason: string,
	}
	cases := []Case {
		{proc(m: ^pages.Page_Mount) {m.templates.pages[0].layout = "sofa"}, `names layout "sofa"`},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].name = ""}, "has no name"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants = nil}, "declares no variant"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants[0].language = "es"}, "has no variant for language en"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants[0].module_url = "desk.js"}, "must be a root-absolute .js path"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants[0].data = "{"}, "data is not valid JSON"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].head = "<title>x</title>"}, "the head is not one a page may add"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants[0].source = "export default function Desk() { return <main/> }"}, "with one <Page />"},
		{proc(m: ^pages.Page_Mount) {m.templates.layouts[0].variants[0].source = "export default function Desk() { return <main> }"}, "Cannot compile layout desk"},
		{proc(m: ^pages.Page_Mount) {m.templates.pages[0].host = .Body}, "the page names no host"},
	}
	for c in cases {
		mount := desk_mount(allocator)
		c.change(&mount)
		captured_before := strings.builder_len(captured.text)
		context.logger = capture_logger(&captured)
		_, ok := pages.prepare_pages(mount, false, allocator, nil)
		context.logger = outer
		text := strings.to_string(captured.text)[captured_before:]
		testing.expectf(t, !ok && strings.contains(text, c.reason), "expected %q in %q", c.reason, text)
	}

	// With isolation a broken layout takes its pages, and no other, with it.
	mount := desk_mount(allocator)
	mount.templates.isolate_page_failures = true
	mount.templates.layouts[0].variants[0].source = "export default function Desk() { return <main/> }"
	context.logger = capture_logger(&captured)
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	context.logger = outer
	if testing.expect(t, ok) {
		testing.expect_value(t, layout_get(cache, "/", allocator).status, core.HTTP_Status.Service_Unavailable)
		testing.expect_value(t, layout_get(cache, "/", allocator, {"Saba-Navigate", "1"}).status, core.HTTP_Status.Service_Unavailable)
		testing.expect_value(t, layout_get(cache, "/items/new", allocator).status, core.HTTP_Status.OK)
	}
}

// Links between the layout's pages are no documents to fetch ahead; every
// other route still is, and so is a link marked to open as a document.
@(test)
layout_documents_prefetch_only_other_documents :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	mount.templates.prefetch_exclude = {"/logout"}
	mount.templates.reserved_paths = {"/api/"}
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, ok) {
		return
	}
	rules_of :: proc(cache: pages.Page_Cache, path: string, allocator: mem.Allocator) -> string {
		header := field(layout_get(cache, path, allocator), "Speculation-Rules")
		if len(header) < 2 {
			return ""
		}
		file := cache.build.files[header[1:len(header) - 1]]
		return string(file.body) if file.content_type == "application/speculationrules+json" else ""
	}
	testing.expect_value(
		t,
		rules_of(cache, "/", allocator),
		`{"prefetch":[{"source":"document","where":{"and":[{"or":[{"and":[{"or":[{"href_matches":{"pathname":"/items/new"}}]},{"not":{"or":[{"href_matches":{"pathname":"/"}}]}}]},{"and":[{"or":[{"href_matches":{"pathname":"/"}},{"href_matches":{"pathname":"/items/new"}},{"href_matches":{"pathname":"/docs/*"}},{"href_matches":{"pathname":"/items/:p1"}}]},{"selector_matches":"[data-saba-reload]"}]}]},{"not":{"or":[{"href_matches":{"pathname":"/__saba/*"}},{"href_matches":{"pathname":"/logout"}}]}},{"not":{"selector_matches":"[data-saba-no-prefetch]"}}]},"eagerness":"moderate"}]}`,
	)
	// From the page outside the layout every page is a document.
	testing.expect(t, strings.contains(rules_of(cache, "/items/new", allocator), `{"href_matches":{"pathname":"/docs/*"}}`))
	// The browser learns the routes in the server's order, and what no page answers.
	found := false
	for _, file in cache.build.files {
		found ||= strings.contains(string(file.body), "/items/new") && strings.contains(string(file.body), "/api/")
	}
	testing.expect(t, found, "no file holds the routes")
}

// Declaring a layout changes nothing for a page that does not name it, and a
// build without layouts holds nothing of them.
@(test)
a_page_without_a_layout_is_as_before :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	for &page in mount.templates.pages {
		page.layout = ""
	}
	unused, unused_ok := pages.prepare_pages(mount, false, allocator, nil)
	mount.templates.layouts = nil
	plain, plain_ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, unused_ok && plain_ok) {
		return
	}
	testing.expect_value(t, unused.build.id, plain.build.id)
	testing.expect_value(t, len(unused.build.files), len(plain.build.files))
	reply := layout_get(plain, "/", allocator, {"Saba-Navigate", "1"})
	testing.expect(t, !strings.contains(string(reply.body), "saba-page") && !strings.contains(field(reply, "Vary"), "Saba-Navigate"))
	for path, file in plain.build.files {
		testing.expectf(t, !strings.contains(string(file.body), "Saba-Navigate"), "%s holds the navigation runtime", path)
	}
}

// The text of the build file that holds the navigation table.
navigation_table_file :: proc(cache: pages.Page_Cache) -> string {
	for path, file in cache.build.files {
		if strings.has_suffix(path, ".mjs") && strings.contains(string(file.body), "/items/:id") && strings.contains(string(file.body), "reserved") {
			return string(file.body)
		}
	}
	return ""
}

description_files :: proc(cache: pages.Page_Cache) -> int {
	count := 0
	for path in cache.build.files {
		count += 1 if strings.has_suffix(path, ".json") && !strings.contains(path, "speculation-rules") else 0
	}
	return count
}

// The option's default is the running server: the same build as without it,
// with no file of a description and none named in the table.
@(test)
navigation_asks_the_server_by_default :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	unset, unset_ok := pages.prepare_pages(mount, false, allocator, nil)
	mount.templates.navigation = .Server
	server, server_ok := pages.prepare_pages(mount, false, allocator, nil)
	mount.templates.navigation = .Files
	files, files_ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, unset_ok && server_ok && files_ok) {
		return
	}
	testing.expect_value(t, unset.build.id, server.build.id)
	testing.expect(t, files.build.id != server.build.id)
	testing.expect_value(t, description_files(server), 0)
	table := navigation_table_file(server)
	testing.expect(t, table != "" && !strings.contains(table, "-0.json"), "the default table names description files")
	testing.expect_value(t, len(files.build.files), len(server.build.files) + 3)
}

// With .Files each route and language has a file that says what the server
// would, less the request's own params and starts, and the table names it.
@(test)
descriptions_are_build_files :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	mount.templates.navigation = .Files
	item := &mount.templates.pages[1]
	spanish := layout_variants("Pieza", allocator)[0]
	spanish.language = "es"
	spanish.data = `{"save":"guardar"}`
	item.variants = slice.concatenate([][]pages.Template_Variant{item.variants, {spanish}}, allocator)
	cache, ok := pages.prepare_pages(mount, false, allocator, nil)
	if !testing.expect(t, ok) {
		return
	}
	testing.expect_value(t, description_files(cache), 4)
	table := navigation_table_file(cache)
	titles := make(map[string]Description, allocator)
	for path, file in cache.build.files {
		if !strings.has_suffix(path, ".json") || strings.contains(path, "speculation-rules") {
			continue
		}
		testing.expectf(t, strings.has_prefix(path, fmt.tprintf("/__saba/build/%s/", cache.build.id)), "%s is outside the generation", path)
		testing.expectf(t, strings.contains(table, path), "the table does not name %s", path)
		request := core.Request{method = .GET, path = path, allocator = allocator}
		reply, matched := pages.serve_build_asset(&request, cache)
		testing.expect(t, matched && reply.status == .OK)
		testing.expect_value(t, field(reply, "Content-Type"), "application/json")
		testing.expect(t, strings.contains(field(reply, "Cache-Control"), "immutable"))
		page: Description
		testing.expectf(t, json.unmarshal(file.body, &page, allocator = allocator) == nil, "%s", string(file.body))
		titles[page.title] = page
	}
	for title in ([]string{"Home", "Item", "Pieza", "Docs"}) {
		testing.expectf(t, title in titles, "%s has no file", title)
	}
	english, other := titles["Item"], titles["Pieza"]
	testing.expect(t, english.generation == cache.build.id && english.layout == "desk" && english.route == "/items/:id" && english.language == "en")
	testing.expect(t, other.language == "es" && other.frame != english.frame && other.route == english.route)
	testing.expect_value(t, other.data.(json.Object)["save"].(json.String), "guardar")
	testing.expect(t, english.entry in cache.build.files && len(english.preload) > 0)
	// The server, which has the request, says the same and fills in the rest.
	served := describe(t, cache, "/items/7", allocator)
	testing.expect(t, served.entry == english.entry && served.frame == english.frame && slice.equal(served.preload, english.preload))
	testing.expect(t, served.params["id"] == "7" && len(english.params) == 0)

	// A description is part of the generation's name.
	item.variants[1].data = `{"save":"grabar"}`
	changed, changed_ok := pages.prepare_pages(mount, false, allocator, nil)
	testing.expect(t, changed_ok && changed.build.id != cache.build.id)
	again, again_ok := pages.prepare_pages(mount, false, allocator, nil)
	testing.expect(t, again_ok && changed.build.id == again.build.id)
}

// What only a request can answer has no file, so the build names the page. A
// page outside every layout is a document either way and keeps its hooks.
@(test)
description_files_refuse_what_needs_a_request :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	captured: Captured_Log
	captured.text = strings.builder_make(allocator)
	outer := context.logger
	hooks := []struct {
		name: string,
		set:  proc(page: ^pages.Compiled_Page),
	} {
		{"authorize", proc(page: ^pages.Compiled_Page) {
				page.authorize = proc(_: rawptr, _: ^core.Request) -> (core.Response, bool) {return {}, true}
			}},
		{"language", proc(page: ^pages.Compiled_Page) {
				page.language = proc(_: rawptr, _: ^core.Request) -> string {return "en"}
			}},
		{"starts", proc(page: ^pages.Compiled_Page) {
				page.starts = proc(_: rawptr, _: ^core.Request) -> []string {return nil}
			}},
	}
	for hook in hooks {
		mount := desk_mount(allocator)
		mount.templates.navigation = .Files
		// It is a fault of the configuration, which isolation does not hide.
		mount.templates.isolate_page_failures = true
		hook.set(&mount.templates.pages[1])
		before := strings.builder_len(captured.text)
		context.logger = capture_logger(&captured)
		_, ok := pages.prepare_pages(mount, false, allocator, nil)
		context.logger = outer
		text := strings.to_string(captured.text)[before:]
		reason := fmt.tprintf("Compiled page /items/[id]: %s needs a request", hook.name)
		testing.expectf(t, !ok && strings.contains(text, reason), "expected %q in %q", reason, text)

		mount = desk_mount(allocator)
		mount.templates.navigation = .Files
		hook.set(&mount.templates.pages[2])
		cache, outside := pages.prepare_pages(mount, false, allocator, nil)
		testing.expectf(t, outside, "%s was refused outside a layout", hook.name)
		testing.expect_value(t, description_files(cache), 3)
	}
}

// Without a page in a layout there is nothing to describe, and the option
// changes no byte. A page that failed to build has no file.
@(test)
description_files_are_only_for_built_pages_of_a_layout :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := desk_mount(allocator)
	for &page in mount.templates.pages {
		page.layout = ""
	}
	server, server_ok := pages.prepare_pages(mount, false, allocator, nil)
	mount.templates.navigation = .Files
	files, files_ok := pages.prepare_pages(mount, false, allocator, nil)
	testing.expect(t, server_ok && files_ok && server.build.id == files.build.id)

	mount = desk_mount(allocator)
	mount.templates.navigation = .Files
	mount.templates.isolate_page_failures = true
	mount.templates.pages[1].variants[0].source = "export default function Broken() { return <p> }"
	outer := context.logger
	context.logger = log.nil_logger()
	broken, broken_ok := pages.prepare_pages(mount, false, allocator, nil)
	context.logger = outer
	testing.expect(t, broken_ok)
	testing.expect_value(t, description_files(broken), 2)
}

// A shell's pages have files too, without a title: the module names it.
@(test)
legacy_pages_have_description_files :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	mount := pages.Page_Mount {
		files         = {{"index.jsx", transmute([]u8)layout_page("Home")}, {"items/[id].jsx", transmute([]u8)layout_page("Item")}},
		module_prefix = "/m/",
		shell_source  = `<!doctype html><html><head><title>x</title></head><body><div id="app"></div><!--saba:page--></body></html>`,
		layout        = "desk",
		templates     = {layouts = desk_mount(allocator).templates.layouts, navigation = .Files},
	}
	cache, ok := legacy_build(mount, false, allocator)
	if !testing.expect(t, ok) {
		return
	}
	testing.expect_value(t, description_files(cache), 2)
	table := navigation_table_file(cache)
	for name in ([]string{"legacy-0.json", "legacy-1.json"}) {
		path := fmt.tprintf("/__saba/build/%s/%s", cache.build.id, name)
		testing.expectf(t, path in cache.build.files && strings.contains(table, path), "%s is missing", path)
	}
}
