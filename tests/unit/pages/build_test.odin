package saba_pages_test

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import core "shared:saba/core"
import modules "shared:saba/modules"
import pages "shared:saba/pages"

field :: proc(reply: core.Response, name: string) -> string {
	for header in reply.headers {
		if strings.equal_fold(header.name, name) {
			return header.value
		}
	}
	return ""
}


@(test)
compiled_documents_keep_their_generation_and_language :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-template-test-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	work := fmt.tprintf("%s/modules", dir)
	assert(os.make_directory(work) == nil)
	write :: proc(root, name, source: string) {
		assert(os.write_entire_file(fmt.tprintf("%s/%s", root, name), source) == nil)
	}
	make_page :: proc(title: string) -> string {
		return fmt.tprintf(
			"import {{extra}} from './data.js'; export const title = '%s'; export default function App() {{return <section><h1>%s</h1><p>%s</p><output>{{extra()}}</output></section>}}",
			title,
			title,
			strings.repeat("Ready to review. ", 80, context.temp_allocator),
		)
	}
	write(work, "en.jsx", make_page("Welcome"))
	write(work, "es.jsx", make_page("Bienvenido"))
	write(
		work,
		"data.js",
		"export const extra = () => 'ready'; export const later = () => import('./later.js'); globalThis.later = later",
	)
	write(work, "later.js", "export {mountSlotWindow} from '/__saba/slot-window.js'; export default 'release A'")
	hook_data := "hook data"
	mount := pages.Page_Mount {
		templates = {
			pages = {
				{
					path = "/items/[id]",
					variants = {
						{
							language = "es",
							module_url = "/ui/es.js",
							source_file = fmt.tprintf("%s/es.jsx", work),
							recovery_label = "Recargar",
						},
						{
							language = "en",
							module_url = "/ui/en.js",
							source_file = fmt.tprintf("%s/en.jsx", work),
							recovery_label = "Reload",
						},
					},
					vary = "Accept-Language",
					no_store = true,
					language = proc(data: rawptr, request: ^core.Request) -> string {
						assert((^string)(data)^ == "hook data")
						return core.header_value(request, "Accept-Language")
					},
					data = &hook_data,
					authorize = proc(data: rawptr, request: ^core.Request) -> (core.Response, bool) {
						if (^string)(data)^ != "hook data" || core.header_value(request, "Cookie") == "" {
							return core.make_response(request, .Unauthorized), false
						}
						return {}, true
					},
				},
			},
		},
	}
	prepare :: proc(
		path: string,
		mount: pages.Page_Mount,
		allocator: mem.Allocator,
	) -> (
		pages.Page_Cache,
		bool,
	) {
		mods, ok := modules.prepare_module_mounts(
			{{directory = path, prefix = "/ui/"}},
			allocator,
		)
		if !ok {
			return {}, false
		}
		return pages.prepare_pages(mount, false, allocator, mods)
	}
	old, ok := prepare(work, mount, allocator)
	if !testing.expect(t, ok, "first build failed") {
		return
	}
	request := core.Request {
		path      = "/items/42",
		method    = .GET,
		allocator = allocator,
	}
	doc, matched := pages.serve_prepared_pages(&request, old, false)
	testing.expect(t, matched && doc.status == .Unauthorized)
	request.headers = {{"Cookie", "a"}, {"Accept-Language", "en"}}
	doc, _ = pages.serve_prepared_pages(&request, old, false)
	body := string(doc.body)
	testing.expect(
		t,
		strings.contains(body, "Welcome") && strings.contains(body, "data-saba-recover"),
	)
	testing.expect(t, strings.contains(body, `lang="en"`) && strings.contains(body, " data-saba-pending") && !strings.contains(body, " inert"))
	testing.expect(t, strings.contains(body, `<body><div id="app" data-saba-host `), "the default host is #app")
	recovery_url := fmt.tprintf("%s%s%s", pages.BUILD_PATH, old.build.id, pages.RECOVERY_STYLESHEET_PATH)
	testing.expect(
		t,
		strings.contains(body, fmt.tprintf(`<link rel="stylesheet" href="%s">`, recovery_url)) &&
		strings.index(body, recovery_url) < strings.index(body, "</head>") &&
		strings.contains(body, `<a data-saba-recover href="">`),
		"the recovery link waits before it shows",
	)
	// Nothing inline that a style-src 'self' policy would block.
	testing.expect(t, !strings.contains(body, "<style") && !strings.contains(body, " style="))
	recovery_request := core.Request {
		method    = .GET,
		path      = recovery_url,
		allocator = allocator,
	}
	sheet, sheet_found := pages.serve_build_asset(&recovery_request, old)
	testing.expect(t, sheet_found && sheet.status == .OK && string(sheet.body) == pages.RECOVERY_STYLESHEET + pages.VIEW_TRANSITION_RULES)
	testing.expect_value(t, field(sheet, "Content-Type"), "text/css; charset=utf-8")
	testing.expect_value(t, field(sheet, "Cache-Control"), "public, max-age=31536000, immutable")
	testing.expect(t, strings.contains(body, old.build.id))
	// Both languages share files for the code they have in common, which the
	// page preloads from its own generation.
	preloads := strings.count(body, `rel="modulepreload"`)
	testing.expectf(
		t,
		preloads >= 1 &&
		preloads == strings.count(body, fmt.tprintf(`<link rel="modulepreload" href="/__saba/build/%s/chunk-`, old.build.id)) &&
		strings.contains(body, fmt.tprintf(`<script type="module" src="/__saba/build/%s/entry-`, old.build.id)),
		"unexpected preloads: %s",
		body,
	)
	testing.expect(t, !strings.contains(body, "later"), "optional imports should be fetched only on use")
	request.path = "/items/99"
	request.headers = {{"Cookie", "b"}, {"Accept-Language", "en"}}
	other, _ := pages.serve_prepared_pages(&request, old, false)
	testing.expect_value(t, string(other.body), body)
	request.headers = {{"Cookie", "a"}, {"Accept-Language", "es"}, {"If-None-Match", "*"}}
	spanish, _ := pages.serve_prepared_pages(&request, old, false)
	testing.expect_value(t, spanish.status, core.HTTP_Status.OK)
	testing.expect(t, strings.contains(string(spanish.body), "Bienvenido"))
	// A no-store document can still be served straight from its encoded build.
	// Even a wildcard validator cannot turn this into a 304.
	request.headers = {
		{"Cookie", "a"},
		{"Accept-Language", "es"},
		{"Accept-Encoding", "br"},
		{"If-None-Match", "*"},
	}
	uncached, _ := pages.serve_prepared_pages(&request, old, false)
	cached_br := old.build.documents["/items/:id"].variants["es"].brotli.body
	testing.expect(t, uncached.status == .OK && uncached.uncoded && len(cached_br) != 0)
	testing.expect_value(t, raw_data(uncached.body), raw_data(cached_br))
	testing.expect_value(t, field(uncached, "Cache-Control"), "private, no-store")
	testing.expect_value(t, field(uncached, "Content-Encoding"), "br")
	testing.expect_value(t, field(uncached, "Vary"), "Accept-Language, Accept-Encoding")
	testing.expect_value(t, field(uncached, "ETag"), "")
	core.content_coding_prepare(&request, &uncached)
	testing.expect_value(t, raw_data(uncached.body), raw_data(cached_br))
	testing.expect_value(t, field(uncached, "Content-Encoding"), "br")

	write(work, "later.js", "export {mountSlotWindow} from '/__saba/slot-window.js'; export default 'release B'")
	current, published := prepare(work, mount, allocator)
	if !testing.expect(t, published && current.build.id != old.build.id) {
		return
	}
	// A build serves only its own generation.
	request.path = fmt.tprintf("/__saba/build/%s/chunk-later.mjs", old.build.id)
	retired, retired_owned := pages.serve_build_asset(&request, current)
	testing.expect(t, retired_owned && retired.status == .Not_Found)
	for version in ([]struct {
			id, expected: string,
			cache:        pages.Page_Cache,
		}{{old.build.id, "release A", old}, {current.build.id, "release B", current}}) {
		current := version.cache
		request.headers = nil
		// The lazily imported module is a file of its own, with what only it uses.
		request.path = fmt.tprintf("/__saba/build/%s/chunk-later.mjs", version.id)
		asset, owned := pages.serve_build_asset(&request, current)
		testing.expect(t, owned && strings.contains(string(asset.body), version.expected))
		testing.expect(t, strings.contains(string(asset.body), "mountSlotWindow"), "the lazy file lacks the slot window")
		imports_later := false
		largest := ""
		prefix := fmt.tprintf("/__saba/build/%s/", version.id)
		for key, file in current.build.files {
			if !strings.has_prefix(key, prefix) || !strings.has_suffix(key, ".mjs") {
				continue
			}
			imports_later ||= strings.contains(string(file.body), `"./chunk-later.mjs"`)
			if largest == "" || len(file.body) > len(current.build.files[largest].body) {
				largest = key
			}
		}
		testing.expect(t, imports_later, "no file imports the lazy file by its name in the generation")
		// The largest file of each generation, which holds the runtime.
		request.path = largest
		request.headers = {{"Accept-Encoding", "gzip"}}
		encoded, hit := pages.serve_build_asset(&request, current)
		testing.expect(t, hit && encoded.uncoded && encoded.status == .OK)
		testing.expect_value(
			t,
			field(encoded, "Cache-Control"),
			"public, max-age=31536000, immutable",
		)
		testing.expect_value(t, field(encoded, "Vary"), "Accept-Encoding")
		testing.expect_value(t, field(encoded, "Content-Encoding"), "gzip")
		testing.expect_value(
			t,
			raw_data(encoded.body),
			raw_data(current.build.files[request.path].gzip.body),
		)
		gzip_tag := field(encoded, "ETag")
		testing.expect(t, strings.has_suffix(gzip_tag, "-gzip\""))
		request.headers = {{"Accept-Encoding", "gzip"}, {"If-None-Match", gzip_tag}}
		validated, _ := pages.serve_build_asset(&request, current)
		testing.expect(t, validated.status == .Not_Modified && len(validated.body) == 0)
		testing.expect_value(t, field(validated, "ETag"), gzip_tag)
		testing.expect_value(t, field(validated, "Vary"), "Accept-Encoding")
		testing.expect_value(t, field(validated, "Cache-Control"), field(encoded, "Cache-Control"))
		request.headers[0].value = "br"
		changed, _ := pages.serve_build_asset(&request, current)
		testing.expect(t, changed.status == .OK && field(changed, "ETag") != gzip_tag)
		testing.expect_value(t, field(changed, "Content-Encoding"), "br")
	}
	write(work, "data.js", "export {extra} from './missing.js'")
	context.logger = log.nil_logger() // The deliberately incomplete candidate reports a build diagnostic.
	_, failed := prepare(work, mount, allocator)
	testing.expect(t, !failed, "published a graph with a missing transitive dependency")
	request.path = "/items/42"
	request.headers = {{"Cookie", "a"}}
	still_ready, _ := pages.serve_prepared_pages(&request, current, false)
	testing.expect(t, strings.contains(string(still_ready.body), current.build.id))

	// A negotiated page selects its language and enforces access before
	// checking any validator. Use the actual bytes from this generation.
	doc_cache := current.build.documents["/items/:id"]
	doc_cache.config.no_store = false
	doc_cache.config.vary = "Accept-Language"
	req := core.Request {
		method    = .GET,
		path      = "/items/42",
		allocator = allocator,
	}
	english_etag := doc_cache.variants["en"].tag
	req.headers = {
		{"Cookie", "a"},
		{"Accept-Language", "es"},
		{"If-None-Match", string(english_etag[:])},
	}
	new_lang := pages.serve_document(&req, doc_cache)
	testing.expect(
		t,
		new_lang.status == .OK && strings.contains(string(new_lang.body), "Bienvenido"),
	)
	spanish_etag := doc_cache.variants["es"].tag
	req.headers[2].value = string(spanish_etag[:])
	same_lang := pages.serve_document(&req, doc_cache)
	testing.expect(t, same_lang.status == .Not_Modified && len(same_lang.body) == 0)
	req.headers = {
		{"Cookie", "a"},
		{"Accept-Language", "es"},
		{"Accept-Encoding", "br"},
		{"If-None-Match", string(spanish_etag[:])},
	}
	coded := pages.serve_document(&req, doc_cache)
	testing.expect(t, coded.status == .OK && coded.uncoded)
	testing.expect_value(t, field(coded, "Content-Encoding"), "br")
	testing.expect_value(t, field(coded, "Cache-Control"), "private, no-cache")
	req.headers[3].value = field(coded, "ETag")
	req.method = .HEAD
	matching := pages.serve_document(&req, doc_cache)
	testing.expect(t, matching.status == .Not_Modified && len(matching.body) == 0)
	testing.expect_value(t, field(matching, "ETag"), field(coded, "ETag"))
	testing.expect_value(t, field(matching, "Vary"), "Accept-Language, Accept-Encoding")
	testing.expect_value(t, field(matching, "Cache-Control"), "private, no-cache")
	req.headers[0].value = ""
	testing.expect_value(
		t,
		pages.serve_document(&req, doc_cache).status,
		core.HTTP_Status.Unauthorized,
	)
}

// A page's starts reach a browser that takes fetch preloads as a Link header
// on the document; one that would fetch them twice gets none.
@(test)
a_document_preloads_the_data_its_page_starts :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	compiled := []pages.Compiled_Page{fixture.mount.templates.pages[0]}
	compiled[0].starts = proc(data: rawptr, request: ^core.Request) -> []string {
		starts := []string{"/api/inbox?page=1", "https://elsewhere.example/x", "/api/a>b", "/__saba/build/x", "/api/me"}
		return slice.clone(starts, request.allocator)
	}
	starting := fixture
	starting.mount.templates.pages = compiled
	cache, ok := delivery_prepare(starting, allocator)
	if !testing.expect(t, ok) {
		return
	}
	document := cache.build.documents["/"]
	request := core.Request{method = .GET, path = "/", allocator = allocator}
	request.headers = {{"Sec-CH-UA", `"Chromium";v="159"`}}
	context.logger = log.nil_logger() // the refused starts are logged
	answer := pages.serve_document(&request, document)
	testing.expect_value(t, answer.status, core.HTTP_Status.OK)
	testing.expect_value(t, field(answer, "Link"), "</api/inbox?page=1>; rel=preload; as=fetch; crossorigin, </api/me>; rel=preload; as=fetch; crossorigin")
	testing.expect(t, strings.has_prefix(field(answer, "Vary"), "Sec-CH-UA"))
	request.headers = {{"Sec-CH-UA", `"Chromium";v="159"`}, {"If-None-Match", field(answer, "ETag")}}
	unchanged := pages.serve_document(&request, document)
	testing.expect(t, unchanged.status == .Not_Modified && field(unchanged, "Link") == "")
	testing.expect_value(t, field(unchanged, "Vary"), field(answer, "Vary"))
	request.headers = {}
	other := pages.serve_document(&request, document)
	testing.expect(t, other.status == .OK && field(other, "Link") == "")
	testing.expect_value(t, field(other, "Vary"), field(answer, "Vary"))
}

// A negotiated document falls back to its first variant, and its caching
// follows its declaration: no-store with Vary: * until selectors are declared,
// public revalidation without authorize, and never a validator in development.
@(test)
compiled_documents_fall_back_to_their_default_and_follow_their_policy :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	delivery_write(fmt.tprintf("%s/hola.jsx", fixture.work), delivery_page("Hola"))
	variants := []pages.Template_Variant {
		fixture.mount.templates.pages[0].variants[0], // "en", the default
		{
			language = "es",
			module_url = "/ui/hola.js",
			source_file = fmt.tprintf("%s/hola.jsx", fixture.work),
			recovery_label = `Recargar "ya" <ahora>`,
		},
	}
	compiled := []pages.Compiled_Page {
		{
			path = "/",
			variants = variants,
			language = proc(_: rawptr, request: ^core.Request) -> string {
				return core.header_value(request, "Accept-Language")
			},
			host = .Body,
		},
	}
	negotiated := fixture
	negotiated.mount.templates.pages = compiled
	cache, ok := delivery_prepare(negotiated, allocator)
	if !testing.expect(t, ok) {
		return
	}
	doc := cache.build.documents["/"]
	request := core.Request {
		method    = .GET,
		path      = "/",
		allocator = allocator,
	}

	for item in ([]struct {
			accept, title: string,
		}{{"es", "Hola"}, {"en", "Alpha"}, {"fr", "Alpha"}, {"", "Alpha"}}) {
		request.headers = {{"Accept-Language", item.accept}}
		reply := pages.serve_document(&request, doc)
		testing.expect_value(t, reply.status, core.HTTP_Status.OK)
		testing.expectf(
			t,
			strings.contains(string(reply.body), fmt.tprintf("<title>%s</title>", item.title)),
			"%q did not select %s",
			item.accept,
			item.title,
		)
		// Undeclared negotiation may read any header: nothing is shared or stored.
		testing.expect_value(t, field(reply, "Vary"), "*")
		testing.expect_value(t, field(reply, "Cache-Control"), "no-store")
		testing.expect_value(t, field(reply, "ETag"), "")
	}
	// Text from the configuration is escaped where it lands in the document.
	request.headers = {{"Accept-Language", "es"}}
	escaped := string(pages.serve_document(&request, doc).body)
	testing.expectf(t, strings.contains(escaped, "Recargar &quot;ya&quot; &lt;ahora&gt;"), "label not escaped in %s", escaped)
	testing.expectf(
		t,
		strings.contains(escaped, `<body data-saba-host data-saba-pending`) && !strings.contains(escaped, `id="app"`),
		"body did not host the page: %s",
		escaped,
	)

	doc.config.vary = "Accept-Language"
	spanish_tag := doc.variants["es"].tag
	spanish := string(spanish_tag[:])
	public := pages.serve_document(&request, doc)
	testing.expect_value(t, field(public, "Cache-Control"), "no-cache")
	testing.expect_value(t, field(public, "ETag"), spanish)
	testing.expect(t, strings.has_prefix(field(public, "Vary"), "Accept-Language"))
	request.headers = {{"Accept-Language", "es"}, {"If-None-Match", spanish}}
	testing.expect_value(t, pages.serve_document(&request, doc).status, core.HTTP_Status.Not_Modified)
	// no_store answers in full each time, whatever it declares.
	doc.config.no_store = true
	stored := pages.serve_document(&request, doc)
	testing.expect(t, stored.status == .OK && field(stored, "Cache-Control") == "no-store" && field(stored, "ETag") == "")
	doc.config.no_store = false

	// Development always sends fresh bytes, whatever the page declares.
	development := pages.serve_document(&request, doc, true)
	testing.expect_value(t, development.status, core.HTTP_Status.OK)
	testing.expect_value(t, field(development, "Cache-Control"), "no-store")
	testing.expect_value(t, field(development, "ETag"), "")
	testing.expect(t, strings.contains(string(development.body), "<title>Hola</title>"))
}

// Only a listed https:// URL stays external; anything else must resolve in the build.
@(test)
immutable_externals_must_be_https :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	linker := pages.Module_Linker {
		input     = make(map[string]string, allocator),
		output    = make(map[string]string, allocator),
		allocator = allocator,
		externals = {"https://cdn.example.com/lib.js", "http://cdn.example.com/plain.js"},
	}
	linker.input["/ui/secure.js"] = `import lib from 'https://cdn.example.com/lib.js'; export default lib`
	linker.input["/ui/plain.js"] = `import lib from 'http://cdn.example.com/plain.js'; export default lib`
	if testing.expect(t, pages.link_module(&linker, "/ui/secure.js"), "a listed https:// import did not link") {
		testing.expect(t, strings.contains(linker.output["/ui/secure.js"], `"https://cdn.example.com/lib.js"`))
	}
	context.logger = log.nil_logger() // The refusal is reported.
	testing.expect(t, !pages.link_module(&linker, "/ui/plain.js"), "a plain http:// import was linked as external")
}

// Every page that built is prefetched on hover, by its route as a path
// pattern; Saba's own paths and the excluded ones never are. The build
// stylesheet cross-fades navigations unless they are turned off.
@(test)
documents_name_the_builds_prefetch_rules :: proc(t: ^testing.T) {
	fixture := delivery_fixture()
	defer delivery_destroy(&fixture)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	base := fixture.mount.templates.pages[0]
	compiled := make([]pages.Compiled_Page, 4, allocator)
	routes := []string{"/", "/items/[id]", "/docs/[...rest]", "/guide/[[...rest]]"}
	for &page, i in compiled {
		page = base
		page.path = routes[i]
	}
	prefetching := fixture
	prefetching.mount.templates.pages = compiled
	prefetching.mount.templates.prefetch_exclude = {"/docs/api/", "/logout"}
	cache, ok := delivery_prepare(prefetching, allocator)
	if !testing.expect(t, ok) {
		return
	}
	request := core.Request{method = .GET, path = "/", allocator = allocator}
	answer := pages.serve_document(&request, cache.build.documents["/"])
	header := field(answer, "Speculation-Rules")
	testing.expect(t, strings.has_prefix(header, `"/__saba/build/`) && strings.has_suffix(header, `/__saba/speculation-rules.json"`))
	rules, found := cache.build.files[header[1:len(header) - 1]]
	if !testing.expectf(t, found, "%s", header) {
		return
	}
	testing.expect_value(t, rules.content_type, "application/speculationrules+json")
	testing.expect_value(
		t,
		string(rules.body),
		`{"prefetch":[{"source":"document","where":{"and":[{"or":[{"href_matches":{"pathname":"/"}},{"href_matches":{"pathname":"/docs/*"}},{"href_matches":{"pathname":"/guide{/*}?"}},{"href_matches":{"pathname":"/items/:p1"}}]},{"not":{"or":[{"href_matches":{"pathname":"/__saba/*"}},{"href_matches":{"pathname":"/docs/api/*"}},{"href_matches":{"pathname":"/logout"}}]}},{"not":{"selector_matches":"[data-saba-no-prefetch]"}}]},"eagerness":"moderate"}]}`,
	)
	style := cache.build.files[fmt.tprintf("/__saba/build/%s/__saba/recover.css", cache.build.id)]
	testing.expect(t, strings.contains(string(style.body), "@view-transition{navigation:auto}"))

	prefetching.mount.templates.prefetch = .Off
	prefetching.mount.templates.view_transitions = .Off
	quiet, quiet_ok := delivery_prepare(prefetching, allocator)
	if !testing.expect(t, quiet_ok) {
		return
	}
	testing.expect_value(t, field(pages.serve_document(&request, quiet.build.documents["/"]), "Speculation-Rules"), "")
	style = quiet.build.files[fmt.tprintf("/__saba/build/%s/__saba/recover.css", quiet.build.id)]
	testing.expect(t, !strings.contains(string(style.body), "view-transition"))
}

// A page imports actions by name from "saba/actions"; a name the application
// does not declare fails the build instead of failing in the browser.
@(test)
compiled_pages_import_declared_actions_only :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	build :: proc(imported: string, allocator: mem.Allocator) -> bool {
		source := fmt.tprintf(
			"import {{%s}} from 'saba/actions'; export default function App() {{return <button onClick={{() => %s({{}})}}>Go</button>}}",
			imported,
			imported,
		)
		mount := pages.Page_Mount {
			templates = {
				actions_module = "import { action } from '/__saba/http.js';\nexport const renameNote = action('renameNote');\n",
				pages = {{path = "/", variants = {{language = "en", module_url = "/ui/app.js", source = source, recovery_label = "Reload"}}}},
			},
		}
		context.logger = log.nil_logger()
		_, ok := pages.prepare_pages(mount, false, allocator, nil)
		return ok
	}
	testing.expect(t, build("renameNote", allocator), "a declared action did not build")
	testing.expect(t, !build("deleteEverything", allocator), "an undeclared action built")
}

// A page that posts a form to an action works without script: nothing marks
// it busy, and the recovery link (which only reloads) stays hidden.
@(test)
compiled_pages_with_action_forms_serve_readers_without_script :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	serve :: proc(source: string, allocator: mem.Allocator) -> (string, string) {
		mount := pages.Page_Mount {
			templates = {
				actions_module = "import { action } from '/__saba/http.js';\nexport const renameNote = action('renameNote');\n",
				pages = {{path = "/", variants = {{language = "en", module_url = "/ui/app.js", source = source, recovery_label = "Reload"}}}},
			},
		}
		cache, ok := pages.prepare_pages(mount, false, allocator, nil)
		if !ok {
			return "", ""
		}
		request := core.Request {
			method    = .GET,
			path      = "/",
			allocator = allocator,
		}
		page, _ := pages.serve_prepared_pages(&request, cache, false)
		request.path = pages.RECOVERY_STYLESHEET_PATH
		style := ""
		for path, file in cache.build.files {
			if strings.has_suffix(path, "/recover.css") || path == pages.RECOVERY_STYLESHEET_PATH {
				style = string(file.body)
			}
		}
		return string(page.body), style
	}
	form, style := serve(
		"import {renameNote} from 'saba/actions'; export const title = 'Note'; export default function App() {return <main><form action={renameNote}><input name='title' /></form></main>}",
		allocator,
	)
	testing.expectf(t, strings.contains(form, `data-saba-form="renameNote"`), "the form was not served:\n%s", form)
	testing.expect(t, !strings.contains(form, "aria-busy"), "a page that works without script was announced as busy")
	testing.expectf(t, strings.contains(style, "@media (scripting:none){[data-saba-recover]{display:none}}"), "recovery style: %q", style)
	plain, _ := serve("export const title = 'Plain'; export default function App() {return <main><p>Hello</p></main>}", allocator)
	testing.expect(t, strings.contains(plain, `aria-busy="true"`), "a page that needs script is no longer announced as busy")
}
