package saba_pages_test

import "core:crypto/sha2"
import "core:encoding/base64"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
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
// before Saba's preloads and the end of the head. Variant data is embedded as inert JSON.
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
	head_end := strings.index(body, "</head>")
	testing.expectf(
		t,
		title >= 0 && title < css && css < scheme && scheme < script && script < head_end,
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
	delivery_write(fmt.tprintf("%s/util.js", fixture.work), "export const util = 'by-prefix'")
	delivery_write(fmt.tprintf("%s/exact.js", fixture.work), "export const util = 'by-exact-alias'")
	aliases := make(map[string]string, allocator)
	aliases["@app/"] = "/__mesa/"
	aliases["@ui/"] = "/ui/"
	aliases["@ui/util.js"] = "./exact.js"
	fixture.mount.templates.aliases = aliases
	fixture.mount.templates.externals = {"/__mesa/"}
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	testing.expect(t, linked_contains(cache, `"/__mesa/shell.js"`), "the external import was rewritten")
	body := string(document(cache, "/", allocator).body)
	testing.expect(t, !strings.contains(body, "/__mesa/"), "a same-origin external was preloaded")
	testing.expect(t, linked_contains(cache, "by-exact-alias") && !linked_contains(cache, "by-prefix"), "an exact alias did not win over its prefix")

	// An external covering the page's own directory never claims the view the
	// build generates there.
	fixture.mount.templates.externals = {"/__mesa/", "/ui/"}
	delivery_write(fmt.tprintf("%s/data.js", fixture.work), "import {shell} from '@app/shell.js'; export const extra = () => shell")
	covered, covered_ok := delivery_prepare(fixture, allocator)
	if testing.expect(t, covered_ok, "prepare with /ui/ external failed") {
		testing.expect(t, !linked_contains(covered, `"/ui/.saba-view-`), "the generated view was left external")
		testing.expect(t, linked_contains(covered, `"/ui/data.js"`), "a /ui/ application import was bundled")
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

// An import map entry stays as written in every module, the map lands in the
// head before any other script, and a static mapped import is preloaded at
// its versioned URL. The CSP source is the hash of the map's exact bytes.
@(test)
import_map_keeps_versioned_modules_as_written :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {mesa} from 'mesa'; export const extra = () => { import('mesa/extra.js'); return mesa }",
	)
	imports := make(map[string]string, allocator)
	imports["mesa"] = "/vendor/mesa.js?v=3"
	imports["mesa/"] = "/vendor/mesa/"
	fixture.mount.templates.import_map = imports
	fixture.mount.templates.head = `<script type="module" src="/early.js"></script>`
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	testing.expect(t, linked_contains(cache, `"mesa"`), "a mapped import was rewritten")
	testing.expect(t, linked_contains(cache, `'mesa/extra.js'`), "a mapped dynamic import was rewritten")
	testing.expect(t, !linked_contains(cache, "/vendor/mesa"), "a mapped import was resolved by the build")
	body := string(document(cache, "/", allocator).body)
	script := `<script type="importmap">{"imports":{"mesa":"/vendor/mesa.js?v=3","mesa/":"/vendor/mesa/"}}</script>`
	mapped := strings.index(body, script)
	early := strings.index(body, `src="/early.js"`)
	preload := strings.index(body, `<link rel="modulepreload" href="/vendor/mesa.js?v=3">`)
	testing.expectf(t, mapped >= 0 && mapped < early && early < preload, "import map order is wrong: %s", body)
	testing.expect(t, !strings.contains(body, "/vendor/mesa/extra.js"), "a dynamic mapped import was preloaded")

	text := `{"imports":{"mesa":"/vendor/mesa.js?v=3","mesa/":"/vendor/mesa/"}}`
	digest: [sha2.DIGEST_SIZE_256]u8
	hasher: sha2.Context_256
	sha2.init_256(&hasher)
	sha2.update(&hasher, transmute([]u8)text)
	sha2.final(&hasher, digest[:])
	encoded, _ := base64.encode(digest[:], allocator = allocator)
	testing.expect_value(t, pages.import_map_source(fixture.mount.templates, allocator), fmt.tprintf("'sha256-%s'", encoded))
	testing.expect_value(t, pages.import_map_source({}, allocator), "")

	context.logger = log.nil_logger()
	Entry :: struct {
		key, url: string,
	}
	for refused in ([]Entry{
		{"/vendor/x.js", "/vendor/x.js"},
		{"./x", "/vendor/x.js"},
		{"node:fs", "/vendor/fs.js"},
		{"a b", "/vendor/x.js"},
		{"x/", "/vendor/x.js"},
		{"x", "/vendor/x/"},
		{"x/", "/vendor/x/?v=1"},
		{"x", "/__saba/dom.js"},
		{"x", "//cdn.example.com/x.js"},
		{"x", "http://cdn.example.com/x.js"},
		{"x", "vendor/x.js"},
		{"x", "/vendor/x.js#y"},
	}) {
		bad := fixture
		entries := make(map[string]string, allocator)
		entries[refused.key] = refused.url
		bad.mount.templates.import_map = entries
		_, prepared := delivery_prepare(bad, allocator)
		testing.expectf(t, !prepared, "import map entry %q -> %q was accepted", refused.key, refused.url)
	}
	bad := fixture
	bad.mount.templates.head = `<script type="importmap">{}</script>`
	_, prepared := delivery_prepare(bad, allocator)
	testing.expect(t, !prepared, "a head import map was accepted beside the build's")
	fixture.mount.templates.import_map = nil
	_, prepared = delivery_prepare(fixture, allocator)
	testing.expect(t, !prepared, "an unmapped bare import linked")
}

// A page names modules it loads later. A build module is preloaded as the file
// that holds it, with that file's static imports; a mapped or external one at
// its own URL.
@(test)
a_page_preloads_what_it_names :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"export const later = () => import('./lazy.js'); export const other = () => import('./other.js'); globalThis.loaders = [later, other]; export const extra = () => 'ready'",
	)
	// util.js is shared by two lazy modules, so it is a file of its own that
	// the lazy module's file imports.
	delivery_write(fmt.tprintf("%s/lazy.js", fixture.work), "import {util} from './util.js'; export const lazy = util")
	delivery_write(fmt.tprintf("%s/other.js", fixture.work), "import {util} from './util.js'; export const other = util + 1")
	delivery_write(fmt.tprintf("%s/util.js", fixture.work), "export const util = 'u'")
	imports := make(map[string]string, allocator)
	imports["mesa/"] = "/vendor/mesa/"
	fixture.mount.templates.import_map = imports
	fixture.mount.templates.immutable_externals = {"https://cdn.example.com/lib.js?v=2"}
	fixture.mount.templates.externals = {"/__mesa/"}
	plain, plain_ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, plain_ok, "prepare failed") {
		return
	}
	plain_body := string(document(plain, "/", allocator).body)
	testing.expect(t, !strings.contains(plain_body, "lazy"), "a dynamic import was preloaded unasked")

	fixture.mount.templates.pages[0].preload = {
		"./lazy.js",
		"mesa/editor.js",
		"https://cdn.example.com/lib.js?v=2",
		"/__mesa/shell.js",
		"./lazy.js",
	}
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare with preloads failed") {
		return
	}
	body := string(document(cache, "/", allocator).body)
	testing.expect_value(t, strings.count(body, `/chunk-lazy.mjs">`), 1)
	testing.expect(t, strings.contains(body, `/chunk-util.mjs">`), "a preloaded module's static import was not preloaded")
	testing.expect(t, !strings.contains(body, "chunk-other"), "a module the page did not name was preloaded")
	testing.expect(t, strings.contains(body, `<link rel="modulepreload" href="/vendor/mesa/editor.js">`), "a mapped preload is missing")
	testing.expect(t, strings.contains(body, `<link rel="modulepreload" href="https://cdn.example.com/lib.js?v=2">`), "an immutable external preload is missing")
	testing.expect(t, strings.contains(body, `<link rel="modulepreload" href="/__mesa/shell.js">`), "a same-origin external preload is missing")

	context.logger = log.nil_logger()
	for refused in ([]string{"./missing.js", "unmapped", "https://cdn.example.com/other.js", "/x.js?y"}) {
		fixture.mount.templates.pages[0].preload = {refused}
		_, prepared := delivery_prepare(fixture, allocator)
		testing.expectf(t, !prepared, "preload %q was accepted", refused)
	}
}

// [...name] serves one document for the rest of the path, [[...name]] for the
// path without it too. A literal, then a single capture, wins first.
@(test)
catch_all_pages_share_one_document :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	original := fixture.mount.templates.pages
	defer fixture.mount.templates.pages = original
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	paths := []string{"/docs/[[...rest]]", "/docs/new", "/docs/[id]/edit", "/[...all]"}
	routes := make([]pages.Compiled_Page, len(paths), allocator)
	for path, index in paths {
		variants := make([]pages.Template_Variant, 1, allocator)
		variants[0] = original[0].variants[0]
		variants[0].module_url = fmt.aprintf("/ui/page-%d.js", index, allocator = allocator)
		routes[index] = {path = path, variants = variants}
	}
	fixture.mount.templates.pages = routes
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	Case :: struct {
		path, route, name, value: string,
	}
	for c in ([]Case{
		{"/docs", "/docs/*rest?", "rest", ""},
		{"/docs/guide/intro", "/docs/*rest?", "rest", "guide/intro"},
		{"/docs/new", "/docs/new", "", ""},
		{"/docs/7/edit", "/docs/:id/edit", "id", "7"},
		{"/docs/a%20b/c", "/docs/*rest?", "rest", "a b/c"},
		{"/about/team", "/*all", "all", "about/team"},
		{"/", "", "", ""},
	}) {
		request := core.Request {
			method    = "GET",
			path      = c.path,
			allocator = allocator,
		}
		response, matched := pages.serve_prepared_pages(&request, cache, false)
		if c.route == "" {
			testing.expectf(t, !matched, "%s matched a page", c.path)
			continue
		}
		body := string(response.body)
		testing.expectf(t, matched && strings.contains(body, fmt.tprintf(`data-route="%s"`, c.route)), "%s did not serve %s", c.path, c.route)
		if c.name != "" {
			testing.expectf(t, core.path_value(&request, c.name) == c.value, "%s: %s is %q", c.path, c.name, core.path_value(&request, c.name))
		}
	}

	context.logger = log.nil_logger()
	for refused in ([]string{"/[...rest]/edit", "/docs/[...]", "/docs/[...a-b]", "/[id]/[...id]"}) {
		bad := make([]pages.Compiled_Page, 1, allocator)
		bad[0] = routes[0]
		bad[0].path = refused
		fixture.mount.templates.pages = bad
		_, prepared := delivery_prepare(fixture, allocator)
		testing.expectf(t, !prepared, "page path %q was accepted", refused)
	}
	clash := make([]pages.Compiled_Page, 2, allocator)
	clash[0], clash[1] = routes[0], routes[3]
	clash[1].path = "/docs/[...other]"
	fixture.mount.templates.pages = clash
	_, prepared := delivery_prepare(fixture, allocator)
	testing.expect(t, !prepared, "two catch-alls at one position were accepted")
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

// A release keeps each bundle file's map on the server, composed back to the
// JSX, and serves none. With source_maps it serves them beside the files.
@(test)
source_maps_lead_back_to_the_jsx :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {Badge} from './badge.js'; export const extra = () => Badge() && 'ready'",
	)
	delivery_write(fmt.tprintf("%s/badge.jsx", fixture.work), "export function Badge() {\n  return <b>badge-text</b>;\n}")
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	entry := ""
	for key, rep in cache.build.files {
		if !strings.contains(key, cache.build.id) {
			continue
		}
		testing.expectf(t, !strings.has_suffix(key, ".map") && !strings.contains(string(rep.body), "sourceMappingURL"), "%s is served with a map", key)
		if strings.contains(key, "/entry-0-0") {
			entry = key
		}
	}
	if !testing.expect(t, entry != "", "no entry file") {
		return
	}
	kept, has_map := cache.build.source_maps[entry]
	if !testing.expect(t, has_map, "a release kept no map") {
		return
	}
	decoded, decoded_ok := pages.decode_source_map(kept, allocator)
	if !testing.expect(t, decoded_ok, "the kept map does not decode") {
		return
	}
	names := strings.join(decoded.sources, " ", allocator)
	for source in ([]string{"ui/page.jsx", "ui/badge.jsx", "ui/data.js", "__saba/dom.js"}) {
		testing.expectf(t, strings.contains(names, source), "%s is not a source: %s", source, names)
	}
	// The generated text maps to the line of the JSX that wrote it.
	code := string(cache.build.files[entry].body)
	at := strings.index(code, "badge-text")
	if testing.expect(t, at >= 0, "the entry lacks the badge") {
		line := strings.count(code[:at], "\n")
		column := at - (strings.last_index(code[:at], "\n") + 1)
		original, found := pages.original_position(decoded, line, column)
		testing.expectf(t, found && strings.has_suffix(decoded.sources[original.source], "badge.jsx") && original.line == 1, "badge-text maps to %v in %v", original, decoded.sources)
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
		case strings.has_suffix(key, "/entry-0-0.mjs"):
			testing.expect(t, strings.has_suffix(body, "\n//# sourceMappingURL=entry-0-0.mjs.map\n"))
			found["entry"] = true
		case strings.has_suffix(key, "/entry-0-0.mjs.map"):
			testing.expect(t, strings.contains(body, `"ui/badge.jsx"`) && strings.contains(body, "return <b>badge-text</b>"))
			testing.expect_value(t, rep.content_type, "application/json")
			found["entry map"] = true
		}
	}
	testing.expectf(t, len(found) == 2, "missing maps: %v", found)
}

// An application imports Saba's modules by name and its own without an
// extension, and a directory by its index. The bundle holds all of them.
@(test)
imports_name_saba_modules_and_leave_extensions_off :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	delivery_write(
		fmt.tprintf("%s/data.js", fixture.work),
		"import {get} from 'saba/http'; import {util} from './util'; import {widget} from './widgets'; globalThis.load = get; export const extra = () => util + widget",
	)
	delivery_write(fmt.tprintf("%s/util.js", fixture.work), "export const util = 'from-util'")
	testing.expect(t, os.make_directory(fmt.tprintf("%s/widgets", fixture.work)) == nil)
	delivery_write(fmt.tprintf("%s/widgets/index.js", fixture.work), "export const widget = 'from-index'")
	cache, ok := delivery_prepare(fixture, allocator)
	if !testing.expect(t, ok, "prepare failed") {
		return
	}
	testing.expect(t, linked_contains(cache, "'from-util'") && linked_contains(cache, "'from-index'"))
	testing.expect(t, linked_contains(cache, "unreadable"), "saba/http is not in the bundle")
	testing.expect(t, !linked_contains(cache, "saba/http"), "saba/http was left for the browser to resolve")

	// An application alias of the same name wins over Saba's.
	delivery_write(fmt.tprintf("%s/mine.js", fixture.work), "export const get = 'my-http'")
	aliases := make(map[string]string, allocator)
	aliases["saba/http"] = "./mine.js"
	fixture.mount.templates.aliases = aliases
	aliased, aliased_ok := delivery_prepare(fixture, allocator)
	if testing.expect(t, aliased_ok, "prepare with an alias failed") {
		testing.expect(t, linked_contains(aliased, "'my-http'"), "Saba's module won over the application's alias")
	}
}
