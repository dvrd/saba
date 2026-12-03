package saba_pages_test

import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import pages "shared:saba/pages"

@(test)
page_generation_gives_different_bytes_different_hashes :: proc(t: ^testing.T) {
	dir, dir_err := os.make_directory_temp("", "saba-hash-test-*", context.allocator)
	if !testing.expect(t, dir_err == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	write_page :: proc(dir, name, label: string) -> string {
		path := fmt.tprintf("%s/%s", dir, name)
		source := fmt.tprintf(
			"export const title = '%s'; export default function App() {{ return <p>%s {{mark%s()}}</p> }}",
			label,
			label,
			label,
		)
		assert(os.write_entire_file(path, transmute([]u8)source) == nil)
		return path
	}
	alpha_path := write_page(dir, "alpha.jsx", "Alpha")
	beta_path := write_page(dir, "beta.jsx", "Beta")
	page_mount :: proc(path: string, allocator: mem.Allocator) -> pages.Page_Mount {
		variants := make([]pages.Template_Variant, 1, allocator)
		variants[0] = {
			language = "en",
			module_url = "/ui/app.js",
			source_file = path,
			recovery_label = "Reload",
		}
		compiled := make([]pages.Compiled_Page, 1, allocator)
		compiled[0] = {
			path = "/",
			variants = variants,
		}
		return {
			templates = {pages = compiled},
		}
	}
	alpha_cache, alpha_ok := pages.prepare_pages(page_mount(alpha_path, allocator), false, allocator)
	beta_cache, beta_ok := pages.prepare_pages(page_mount(beta_path, allocator), false, allocator)
	alpha := alpha_cache.build
	beta := beta_cache.build
	if !testing.expect(t, alpha_ok && beta_ok, "page generation failed") {
		return
	}
	alpha_doc, alpha_found := alpha.documents["/"]
	beta_doc, beta_found := beta.documents["/"]
	if !testing.expect(t, alpha_found && beta_found) {
		return
	}
	alpha_html, alpha_lang := alpha_doc.variants["en"]
	beta_html, beta_lang := beta_doc.variants["en"]
	if !testing.expect(t, alpha_lang && beta_lang) {
		return
	}
	testing.expect(t, string(alpha_html.body) != string(beta_html.body))
	testing.expect(t, alpha_html.tag != beta_html.tag)

	Hash_Item :: struct {
		body: string,
		tag:  [66]u8,
	}
	items := make([dynamic]Hash_Item, allocator)
	append(&items, Hash_Item{string(alpha_html.body), alpha_html.tag})
	append(&items, Hash_Item{string(beta_html.body), beta_html.tag})
	for _, file in alpha.files {
		append(&items, Hash_Item{string(file.body), file.tag})
	}
	for _, file in beta.files {
		append(&items, Hash_Item{string(file.body), file.tag})
	}
	if !testing.expect(t, len(items) >= 4) {
		return
	}
	differed := false
	for i in 0 ..< len(items) {
		for j in i + 1 ..< len(items) {
			if items[i].body != items[j].body {
				differed = true
				testing.expect(t, items[i].tag != items[j].tag)
			} else {
				testing.expect(t, items[i].tag == items[j].tag)
			}
		}
	}
	testing.expect(t, differed)
}
