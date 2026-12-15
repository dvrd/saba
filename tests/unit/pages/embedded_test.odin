package saba_pages_test

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:testing"
import assets "shared:saba/assets"
import core "shared:saba/core"
import modules "shared:saba/modules"
import pages "shared:saba/pages"

EMBEDDED_SHELL :: "<html><body><main><!--saba:page--></main></body></html>"
EMBEDDED_PAGE :: "export default () => null;"

embedded_page_get :: proc(cache: pages.Page_Cache, path: string, development: bool, allocator: mem.Allocator) -> (core.Response, bool) {
	request := core.Request {
		allocator = allocator,
		method    = "GET",
		path      = path,
	}
	return pages.serve_prepared_pages(&request, cache, development)
}

// Legacy pages named by in-memory sources, with the shell's text, build and
// serve what the same directory and shell file do: the same generation.
@(test)
legacy_pages_serve_embedded_sources_as_from_disk :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "saba-pages-embedded-*", context.allocator)
	assert(directory_error == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	assert(os.make_directory(fmt.tprintf("%s/items", directory)) == nil)
	page := transmute([]u8)string(EMBEDDED_PAGE)
	files := []assets.Embedded_File{{"index.jsx", page}, {"about.jsx", page}, {"items/[id].jsx", page}, {".draft.jsx", page}, {"notes.txt", page}}
	for file in files {
		assert(os.write_entire_file(fmt.tprintf("%s/%s", directory, file.name), file.data) == nil)
	}
	shell := fmt.tprintf("%s/shell.html", directory)
	assert(os.write_entire_file(shell, EMBEDDED_SHELL) == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	for development in ([]bool{false, true}) {
		disk, disk_ok := legacy_build({directory = directory, shell = shell, module_prefix = "/m/"}, development, allocator)
		memory, memory_ok := legacy_build({files = files, shell_source = EMBEDDED_SHELL, module_prefix = "/m/"}, development, allocator)
		if !testing.expect(t, disk_ok && memory_ok) {
			return
		}
		testing.expect_value(t, len(memory.build.documents), 3)
		testing.expect_value(t, memory.build.id, disk.build.id)
		for path in ([]string{"/", "/about", "/items/7", "/.draft", "/notes", "/missing"}) {
			expected, expected_matched := embedded_page_get(disk, path, development, allocator)
			actual, matched := embedded_page_get(memory, path, development, allocator)
			testing.expectf(t, matched == expected_matched, "%s matched %v (development %v)", path, matched, development)
			testing.expectf(t, actual.status == expected.status, "%s: %v, disk %v", path, actual.status, expected.status)
			testing.expectf(t, string(actual.body) == string(expected.body), "%s body differs (development %v)", path, development)
			testing.expect_value(t, field(actual, "ETag"), field(expected, "ETag"))
		}
		about, _ := embedded_page_get(memory, "/about", development, allocator)
		testing.expect_value(t, about.status, core.HTTP_Status.OK)
	}
}

@(test)
legacy_pages_refuse_mixed_or_missing_sources :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "saba-pages-embedded-*", context.allocator)
	assert(directory_error == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	shell := fmt.tprintf("%s/shell.html", directory)
	assert(os.write_entire_file(shell, EMBEDDED_SHELL) == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	page := transmute([]u8)string(EMBEDDED_PAGE)
	files := []assets.Embedded_File{{"index.jsx", page}}

	for mount in ([]pages.Page_Mount {
			{directory = directory, files = files, shell = shell, module_prefix = "/m/"},
			{files = files, shell = shell, shell_source = EMBEDDED_SHELL, module_prefix = "/m/"},
			{files = files, module_prefix = "/m/"},
			{files = files, shell_source = "<main></main>", module_prefix = "/m/"},
			{files = {{"../index.jsx", page}}, shell_source = EMBEDDED_SHELL, module_prefix = "/m/"},
			{files = files, shell_source = EMBEDDED_SHELL, module_prefix = "/m/", limits = {max_file_bytes = 8}},
			{files = {{"a.jsx", page}, {"b.jsx", page}}, shell_source = EMBEDDED_SHELL, module_prefix = "/m/", limits = {max_files = 1}},
			{files = {{"about.jsx", page}, {"about.jsx", page}}, shell_source = EMBEDDED_SHELL, module_prefix = "/m/"},
		}) {
		quiet :: proc(mount: pages.Page_Mount, allocator: mem.Allocator) -> bool {
			context.logger = log.nil_logger()
			_, prepared := pages.prepare_pages(mount, false, allocator)
			return prepared
		}
		testing.expectf(t, !quiet(mount, allocator), "%v prepared", mount)
	}
}

// Two different names for one route are a directory case, not a repeat.
@(test)
legacy_pages_keep_a_directory_index_over_a_sibling :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	page := transmute([]u8)string(EMBEDDED_PAGE)
	mount := pages.Page_Mount {
		files         = {{"about.jsx", page}, {"about/index.jsx", page}},
		shell_source  = EMBEDDED_SHELL,
		module_prefix = "/m/",
	}
	context.logger = log.nil_logger()
	_, prepared := legacy_build(mount, false, allocator)
	testing.expect(t, prepared)
}

// A template given as text builds the same documents, under the same generation,
// as the file that holds that text.
@(test)
compiled_templates_build_from_source_text_as_from_files :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "saba-template-embedded-*", context.allocator)
	assert(directory_error == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	source := "import {extra} from './data.js'; export const title = 'Welcome'; export default function App() {return <section><h1>Welcome</h1><output>{extra()}</output></section>}"
	data := "export const extra = () => 'ready';"
	path := fmt.tprintf("%s/en.jsx", directory)
	assert(os.write_entire_file(path, source) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/data.js", directory), data) == nil)
	mods, mods_ok := modules.prepare_module_mounts(
		{{files = {{"data.js", transmute([]u8)data}}, prefix = "/ui/"}},
		allocator,
	)
	if !testing.expect(t, mods_ok) {
		return
	}
	variant := pages.Template_Variant {
		language       = "en",
		module_url     = "/ui/en.js",
		recovery_label = "Reload",
	}
	from_file, from_text := variant, variant
	from_file.source_file = path
	from_text.source = source
	build :: proc(
		variant: pages.Template_Variant,
		mods: []modules.Module_Cache,
		allocator: mem.Allocator,
		limits := assets.Asset_Limits{},
		quiet := false,
	) -> (
		pages.Page_Cache,
		bool,
	) {
		// A refused build logs why; that log is expected here.
		context.logger = quiet ? log.nil_logger() : context.logger
		variants := make([]pages.Template_Variant, 1, allocator)
		variants[0] = variant
		compiled := make([]pages.Compiled_Page, 1, allocator)
		compiled[0] = {path = "/welcome", variants = variants, revalidate = true}
		return pages.prepare_pages({templates = {pages = compiled}, limits = limits}, false, allocator, mods)
	}
	disk, disk_ok := build(from_file, mods, allocator)
	memory, memory_ok := build(from_text, mods, allocator)
	if !testing.expect(t, disk_ok && memory_ok) {
		return
	}
	testing.expect_value(t, memory.build.id, disk.build.id)
	expected, _ := embedded_page_get(disk, "/welcome", false, allocator)
	actual, matched := embedded_page_get(memory, "/welcome", false, allocator)
	testing.expect(t, matched && actual.status == .OK)
	testing.expect_value(t, string(actual.body), string(expected.body))
	testing.expect_value(t, field(actual, "ETag"), field(expected, "ETag"))

	both, neither := variant, variant
	both.source_file, both.source = path, source
	for refused in ([]pages.Template_Variant{both, neither}) {
		_, prepared := build(refused, mods, allocator, quiet = true)
		testing.expect(t, !prepared)
	}
	// The per-file limit holds for text as for a file.
	_, limited_file := build(from_file, mods, allocator, {max_file_bytes = len(source) - 1}, quiet = true)
	_, limited_text := build(from_text, mods, allocator, {max_file_bytes = len(source) - 1}, quiet = true)
	testing.expect(t, !limited_file && !limited_text)
	broken := from_text
	broken.source = "export default () => <b>"
	_, compiled := build(broken, mods, allocator, quiet = true)
	testing.expect(t, !compiled)
}
