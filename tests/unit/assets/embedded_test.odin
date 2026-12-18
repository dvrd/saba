package saba_assets

import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"

// What an application embeds with #load_directory, and the same tree on disk.
embedded_test_files :: proc(allocator: mem.Allocator) -> []Embedded_File {
	files := make([]Embedded_File, 8, allocator)
	files[0] = {"site.css", encoding_text(8192, allocator)}
	files[1] = {"img/logo.svg", transmute([]u8)string(`<svg xmlns="http://www.w3.org/2000/svg"/>`)}
	files[2] = {"empty.txt", nil}
	files[3] = {".DS_Store", transmute([]u8)string("finder")}
	files[4] = {"widget.jsx", transmute([]u8)string("export default () => <b/>")}
	files[5] = {"panel.TSX", transmute([]u8)string("export default (): unknown => <b/>")}
	files[6] = {"ids.ts", transmute([]u8)string("export type Id = number;")}
	files[7] = {"img/globals.d.ts", transmute([]u8)string("declare const x: number;")}
	return files
}

embedded_test_directory :: proc(files: []Embedded_File) -> string {
	directory := asset_test_directory()
	assert(os.make_directory(fmt.tprintf("%s/img", directory)) == nil)
	for file in files {
		assert(os.write_entire_file(fmt.tprintf("%s/%s", directory, file.name), file.data) == nil)
	}
	return directory
}

// A mount of files held in memory answers every request exactly as the same
// files in a directory do: body, type, validator, encodings and refusals.
@(test)
asset_mounts_serve_embedded_files_as_from_disk :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	files := embedded_test_files(allocator)
	directory := embedded_test_directory(files)
	defer delete(directory)
	defer os.remove_all(directory)

	disk, disk_error := prepare_assets_bounded({{directory = directory, prefix = "/web/"}}, {}, context.allocator)
	if !testing.expect_value(t, disk_error.kind, Asset_Error_Kind.None) {
		return
	}
	defer destroy_assets(&disk, context.allocator)
	memory, memory_error := prepare_assets_bounded({{files = files, prefix = "/web/"}}, {}, context.allocator)
	if !testing.expect_value(t, memory_error.kind, Asset_Error_Kind.None) {
		return
	}
	defer destroy_assets(&memory, context.allocator)
	testing.expect_value(t, len(memory[0].files), 3)
	testing.expect_value(t, len(memory[0].files), len(disk[0].files))
	// The application's bytes are served, not a copy of them.
	testing.expect(t, raw_data(memory[0].files["site.css"].body) == raw_data(files[0].data))

	for path in ([]string {
			"/web/site.css",
			"/web/img/logo.svg",
			"/web/empty.txt",
			"/web/.DS_Store",
			"/web/widget.jsx",
			"/web/panel.TSX",
			"/web/ids.ts",
			"/web/img/globals.d.ts",
			"/web/missing.txt",
			"/web/../site.css",
			"/web/img/%2e%2e/site.css",
		}) {
		for encoding in ([]string{"", "gzip", "br"}) {
			for development in ([]bool{false, true}) {
				request := Request {
					allocator = allocator,
					method    = .GET,
					path      = path,
					headers   = {{"Accept-Encoding", encoding}},
				}
				expected, expected_matched := serve_assets(&request, disk, false)
				actual, matched := serve_assets(&request, memory, development)
				testing.expectf(t, matched == expected_matched, "%s matched %v", path, matched)
				testing.expectf(
					t,
					actual.status == expected.status,
					"%s (%s, development %v): %v, disk %v",
					path,
					encoding,
					development,
					actual.status,
					expected.status,
				)
				testing.expectf(t, string(actual.body) == string(expected.body), "%s (%s) body differs", path, encoding)
				for name in ([]string{"Content-Type", "ETag", "Content-Encoding", "Vary", "Cache-Control"}) {
					want, _ := encoding_field(expected, name)
					got, _ := encoding_field(actual, name)
					testing.expectf(t, got == want, "%s (%s) %s: %q, disk %q", path, encoding, name, got, want)
				}
			}
		}
	}

	// The validator revalidates the same way.
	request := Request {
		allocator = allocator,
		method    = .GET,
		path      = "/web/img/logo.svg",
	}
	first, _ := serve_assets(&request, memory)
	tag, _ := encoding_field(first, "ETag")
	request.headers = {{"If-None-Match", tag}}
	again, _ := serve_assets(&request, memory)
	testing.expect_value(t, again.status, .Not_Modified)
}

// Teardown frees what preparation allocated and never the borrowed bytes.
@(test)
asset_embedded_teardown_releases_only_what_it_owns :: proc(t: ^testing.T) {
	state := Asset_Test_Allocator {
		backing = context.allocator,
	}
	allocator := mem.Allocator{asset_test_allocate, &state}
	files := embedded_test_files(context.allocator)
	defer {
		for file in files[:1] {
			delete(file.data)
		}
		delete(files)
	}
	caches, error := prepare_assets_bounded({{files = files}}, {}, allocator)
	testing.expect_value(t, error.kind, Asset_Error_Kind.None)
	calls := state.calls
	destroy_assets(&caches, allocator)
	testing.expect_value(t, state.live, 0)

	// A failed compression only leaves that encoding out; any other failed
	// allocation refuses the mount and leaves nothing behind.
	refused := 0
	for index in 1 ..= calls {
		state = {
			backing = context.allocator,
			fail_at = index,
		}
		result, failure := prepare_assets_bounded({{files = files}}, {}, allocator)
		if failure.kind == .None {
			testing.expect(t, raw_data(result[0].files["site.css"].body) == raw_data(files[0].data))
			destroy_assets(&result, allocator)
		} else {
			refused += 1
			testing.expect_value(t, failure.kind, Asset_Error_Kind.Allocation_Failed)
			testing.expect(t, result == nil)
		}
		testing.expect_value(t, state.live, 0)
	}
	testing.expect(t, refused > 5)
}

@(test)
asset_embedded_mounts_refuse_what_a_directory_could_not_hold :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	one := []Embedded_File{{"one.txt", transmute([]u8)string("1234")}, {"two.txt", transmute([]u8)string("5678")}}

	for item in ([]struct {
			mount: Asset_Mount,
			kind:  Asset_Error_Kind,
		} {
			{{}, .Invalid_Mount},
			{{prefix = "/web/"}, .Invalid_Mount},
			{{directory = directory, files = one}, .Invalid_Mount},
			{{files = one, prefix = "relative/"}, .Invalid_Mount},
			{{files = {{"", nil}}}, .Outside_Mount},
			{{files = {{"../secret.txt", nil}}}, .Outside_Mount},
			{{files = {{"/etc/passwd", nil}}}, .Outside_Mount},
			{{files = {{"a//b.txt", nil}}}, .Outside_Mount},
			{{files = {{"a/./b.txt", nil}}}, .Outside_Mount},
			{{files = {{"a/", nil}}}, .Outside_Mount},
			{{files = {{`a\b.txt`, nil}}}, .Outside_Mount},
			{{files = {{"c:b.txt", nil}}}, .Outside_Mount},
			{{files = {{"a\x00.txt", nil}}}, .Outside_Mount},
			{{files = {{"one.txt", nil}, {"one.txt", nil}}}, .Invalid_Mount},
		}) {
		result, error := prepare_assets_bounded({item.mount}, {}, context.allocator)
		testing.expectf(t, error.kind == item.kind, "%v: %v, expected %v", item.mount.files, error.kind, item.kind)
		testing.expect(t, result == nil)
		destroy_assets(&result, context.allocator)
	}

	// The limits a directory of the same files meets.
	for item in ([]struct {
			limits: Asset_Limits,
			kind:   Asset_Error_Kind,
		} {
			{{max_files = 1}, .File_Limit},
			{{max_entries = 1}, .Entry_Limit},
			{{max_file_bytes = 3}, .File_Bytes},
			{{max_total_bytes = 7}, .Total_Bytes},
			{{max_total_bytes = 3}, .Total_Bytes},
		}) {
		asset_test_write(directory, "one.txt", "1234")
		asset_test_write(directory, "two.txt", "5678")
		from_disk, disk_error := prepare_assets_bounded({{directory = directory}}, item.limits, context.allocator)
		testing.expect_value(t, disk_error.kind, item.kind)
		testing.expect(t, from_disk == nil)
		result, error := prepare_assets_bounded({{files = one}}, item.limits, context.allocator)
		testing.expectf(t, error.kind == item.kind, "%v: %v, expected %v", item.limits, error.kind, item.kind)
		testing.expect(t, result == nil)
		destroy_assets(&result, context.allocator)
	}
	exact, error := prepare_assets_bounded({{files = one}}, {max_files = 2, max_file_bytes = 4, max_total_bytes = 8}, context.allocator)
	testing.expect_value(t, error.kind, Asset_Error_Kind.None)
	destroy_assets(&exact, context.allocator)
}
