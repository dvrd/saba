package saba_pages_test

import core "shared:saba/core"
import modules "shared:saba/modules"
import pages "shared:saba/pages"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

page_fixture :: proc(directory: string) -> pages.Page_Mount {
	assert(os.write_entire_file(fmt.tprintf("%s/index.jsx", directory), "export default () => 'home-page';") == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/about.jsx", directory), "export default () => 'about-page';") == nil)
	shell := fmt.tprintf("%s/shell.html", directory)
	assert(os.write_entire_file(shell, "<html><body><main><!--saba:page--></main></body></html>") == nil)

	return {directory = directory, shell = shell, module_prefix = "/m/"}
}

// Builds legacy pages as the application does: the page directory is also a
// module mount at the pages' module prefix, and both are build input.
legacy_build :: proc(mount: pages.Page_Mount, development: bool, allocator: mem.Allocator) -> (pages.Page_Cache, bool) {
	source := modules.Module_Mount{directory = mount.directory, files = mount.files, prefix = mount.module_prefix}
	mounts, ok := modules.prepare_module_mounts({source}, allocator)
	if !ok {
		return {}, false
	}
	return pages.prepare_pages(mount, development, allocator, mounts)
}

// The code of the bundle a legacy document starts: its data-saba-page script.
legacy_entry_code :: proc(cache: pages.Page_Cache, html: string) -> string {
	at := strings.index(html, "<script type=\"module\" src=\"")
	if at < 0 {
		return ""
	}
	rest := html[at + len("<script type=\"module\" src=\""):]
	src := rest[:strings.index_byte(rest, '"')]
	return string(cache.build.files[src].body)
}

// Each legacy page is a document of the build: the shell, the page's bundle
// started where <!--saba:page--> stood, and its chunks preloaded before it.
@(test)
legacy_pages_are_bundled_once_at_prepare :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "saba-pages-*", context.allocator)
	assert(directory_error == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	mount := page_fixture(directory)

	prepare_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&prepare_arena)
	defer mem.dynamic_arena_destroy(&prepare_arena)
	cache, ok := legacy_build(mount, false, mem.dynamic_arena_allocator(&prepare_arena))
	if !testing.expect(t, ok) {
		return
	}
	testing.expect_value(t, len(cache.build.documents), 2)

	request_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&request_arena)
	defer mem.dynamic_arena_destroy(&request_arena)
	request := core.Request {
		allocator = mem.dynamic_arena_allocator(&request_arena),
		method    = "GET",
		path      = "/about",
	}

	first, matched := pages.serve_prepared_pages(&request, cache, false)
	testing.expect(t, matched)
	testing.expect_value(t, first.status, core.HTTP_Status.OK)
	html := string(first.body)
	build := fmt.tprintf("/__saba/build/%s/", cache.build.id)
	testing.expectf(t, strings.has_prefix(html, "<html><body><main><link rel=\"modulepreload\""), "the preloads do not stand before the entry: %s", html)
	testing.expect(t, strings.contains(html, fmt.tprintf(`<script type="module" src="%s`, build)))
	testing.expect(t, strings.contains(html, ` data-saba-page data-generation="`))
	testing.expect(t, strings.contains(html, `data-route="/about" data-saba-report></script></main></body></html>`))
	testing.expect(t, !strings.contains(html, "/m/about.js"), "the document names the page's source module")
	testing.expect(t, strings.contains(legacy_entry_code(cache, html), "about-page"), "the entry does not hold the page")

	// The same prepared bytes are served again: nothing is rebuilt per request.
	second, again := pages.serve_prepared_pages(&request, cache, false)
	testing.expect(t, again)
	testing.expect(t, raw_data(first.body) == raw_data(second.body))

	request.path = "/missing"
	_, missing := pages.serve_prepared_pages(&request, cache, false)
	testing.expect(t, !missing)

	// A page whose module no mount holds fails the build.
	{
		context.logger = log.nil_logger()
		_, alone := pages.prepare_pages(mount, false, mem.dynamic_arena_allocator(&prepare_arena))
		testing.expect(t, !alone, "a legacy page built without its module")
	}
}

// Development builds legacy pages the same way; a rebuild sees new pages.
@(test)
development_rebuilds_see_new_legacy_pages :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "saba-pages-*", context.allocator)
	assert(directory_error == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	mount := page_fixture(directory)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	cache, ok := legacy_build(mount, true, allocator)
	testing.expect(t, ok)

	request := core.Request {
		allocator = allocator,
		method    = "GET",
		path      = "/extra",
	}
	_, missing := pages.serve_prepared_pages(&request, cache, true)
	testing.expect(t, !missing)
	assert(os.write_entire_file(fmt.tprintf("%s/extra.jsx", directory), "export default () => 'extra-page';") == nil)
	rebuilt, rebuilt_ok := legacy_build(mount, true, allocator)
	testing.expect(t, rebuilt_ok)
	response, found := pages.serve_prepared_pages(&request, rebuilt, true)
	testing.expect(t, found)
	testing.expect(t, strings.contains(legacy_entry_code(rebuilt, string(response.body)), "extra-page"))
}

@(test)
parameterized_page_routes :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-routes-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	mount := page_fixture(dir)
	assert(os.make_directory(fmt.tprintf("%s/items", dir)) == nil)
	for name in ([]string{"[id]", "new"}) {
		assert(os.write_entire_file(fmt.tprintf("%s/items/%s.jsx", dir, name), "export default () => null;") == nil)
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	for development in ([]bool{false, true}) {
		cache, ok := legacy_build(mount, development, allocator)
		if !testing.expect(t, ok) { return }
		request := core.Request{method = "GET", path = "/items/%E5%B1%B1", allocator = allocator}
		result, matched := pages.serve_prepared_pages(&request, cache, development)
		testing.expect(t, matched && strings.contains(string(result.body), `data-route="/items/:id"`))
		testing.expect_value(t, core.path_value(&request, "id"), "山")
		request.path = "/items/new"
		literal, exact := pages.serve_prepared_pages(&request, cache, development)
		testing.expect(t, exact && strings.contains(string(literal.body), `data-route="/items/new"`))
		for path in ([]string{"/items/", "/items/42/", "/items/a%2fb", "/items/a%5Cb", "/items/%ff", "/items/%GG"}) {
			request.path = path
			_, invalid := pages.serve_prepared_pages(&request, cache, development)
			testing.expectf(t, !invalid, "page accepted %s", path)
		}
	}
	assert(os.write_entire_file(fmt.tprintf("%s/items/[slug].jsx", dir), "export default () => null;") == nil)
	context.logger = log.nil_logger()
	_, ambiguous := legacy_build(mount, false, allocator)
	testing.expect(t, !ambiguous)
}

// Which page answers never depends on the order a directory lists its files.
@(test)
page_route_precedence_is_independent_of_listing_order :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-precedence-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	mount := page_fixture(dir)
	page :: "export default () => null;"
	names := []string{"docs", "guide", "zeta", "alpha"}
	// A file and its directory index claim one route; the index wins.
	for name in names {
		assert(os.make_directory(fmt.tprintf("%s/%s", dir, name)) == nil)
		assert(os.write_entire_file(fmt.tprintf("%s/%s.jsx", dir, name), fmt.tprintf("export default () => '%s-file';", name)) == nil)
		assert(os.write_entire_file(fmt.tprintf("%s/%s/index.jsx", dir, name), fmt.tprintf("export default () => '%s-index';", name)) == nil)
	}
	// /shop/[item] and /[section]/cart both match /shop/cart: the earlier literal wins.
	assert(os.make_directory(fmt.tprintf("%s/shop", dir)) == nil)
	assert(os.make_directory(fmt.tprintf("%s/[section]", dir)) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/shop/[item].jsx", dir), page) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/[section]/cart.jsx", dir), page) == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	context.logger = log.nil_logger() // Each duplicate route is reported.

	for development in ([]bool{false, true}) {
		cache, ok := legacy_build(mount, development, allocator)
		if !testing.expect(t, ok) {
			return
		}
		request := core.Request {
			method    = "GET",
			allocator = allocator,
		}
		for name in names {
			request.path = fmt.tprintf("/%s", name)
			reply, found := pages.serve_prepared_pages(&request, cache, development)
			testing.expectf(
				t,
				found && strings.contains(legacy_entry_code(cache, string(reply.body)), fmt.tprintf("%s-index", name)),
				"/%s is not its directory index (development %v)",
				name,
				development,
			)
		}
		request.path = "/shop/cart"
		reply, found := pages.serve_prepared_pages(&request, cache, development)
		testing.expect(t, found && strings.contains(string(reply.body), `data-route="/shop/:item"`))
		testing.expect_value(t, core.path_value(&request, "item"), "cart")
		request.path = "/home/cart"
		other, matched := pages.serve_prepared_pages(&request, cache, development)
		testing.expect(t, matched && strings.contains(string(other.body), `data-route="/:section/cart"`))
		testing.expect_value(t, core.path_value(&request, "section"), "home")
	}
}
