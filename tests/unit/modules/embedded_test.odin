package saba_modules

import assets "../assets"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"

// The runner copies this file into src/modules of a copy of the checkout, so
// the fixture is two directories up, both for #load_directory and on disk.
EMBEDDED_FIXTURE :: #directory + "/../../tests/fixtures/ui"

embedded_field :: proc(response: Response, name: string) -> string {
	for header in response.headers {
		if strings.equal_fold(header.name, name) {
			return header.value
		}
	}
	return ""
}

// What #load_directory embeds compiles and serves exactly as the directory it
// came from: the same JSX output, validators and encodings, and the same 404s.
@(test)
module_mounts_serve_embedded_files_as_from_disk :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	files: []assets.Embedded_File = #load_directory("../../tests/fixtures/ui")

	disk, disk_ok := prepare_module_mounts({{directory = EMBEDDED_FIXTURE, prefix = "/ui/"}}, false, allocator)
	memory, memory_ok := prepare_module_mounts({{files = files, prefix = "/ui/"}}, false, allocator)
	if !testing.expect(t, disk_ok && memory_ok) {
		return
	}
	testing.expect(t, len(disk[0].files) > 10)
	testing.expect_value(t, len(memory[0].files), len(disk[0].files))

	// Development compiles in-memory files once, at startup, and serves that build.
	development, development_ok := prepare_module_mounts({{files = files, prefix = "/ui/"}}, true, allocator)
	if !testing.expect(t, development_ok) {
		return
	}

	paths := make([dynamic]string, allocator)
	for key in disk[0].files {
		append(&paths, strings.concatenate({"/ui/", key}, allocator))
	}
	append(&paths, "/ui/item.jsx", "/ui/missing.js", "/ui/../item.js", "/ui/%2e%2e/item.js")

	for path in paths {
		for encoding in ([]string{"", "gzip", "br"}) {
			request := Request {
				method    = "GET",
				path      = path,
				headers   = {{"Accept-Encoding", encoding}},
				allocator = allocator,
			}
			expected, expected_matched := serve_prepared_modules(&request, disk, false)
			for response_of in ([]proc(request: ^Request, memory, development: []Module_Cache) -> (Response, bool) {
					proc(request: ^Request, memory, _: []Module_Cache) -> (Response, bool) {
						return serve_prepared_modules(request, memory, false)
					},
					proc(request: ^Request, _, development: []Module_Cache) -> (Response, bool) {
						return serve_prepared_modules(request, development, true)
					},
					proc(request: ^Request, _, development: []Module_Cache) -> (Response, bool) {
						return serve_development_modules(request, development, nil)
					},
				}) {
				actual, matched := response_of(&request, memory, development)
				testing.expectf(t, matched == expected_matched, "%s matched %v", path, matched)
				testing.expectf(t, actual.status == expected.status, "%s (%s): %v, disk %v", path, encoding, actual.status, expected.status)
				testing.expectf(t, string(actual.body) == string(expected.body), "%s (%s) body differs", path, encoding)
				for name in ([]string{"Content-Type", "ETag", "Content-Encoding", "Vary", "Cache-Control"}) {
					testing.expectf(
						t,
						embedded_field(actual, name) == embedded_field(expected, name),
						"%s (%s) %s: %q, disk %q",
						path,
						encoding,
						name,
						embedded_field(actual, name),
						embedded_field(expected, name),
					)
				}
			}
		}
	}

	// Exclusions apply to in-memory files as to a directory.
	excluded, excluded_ok := prepare_module_mounts({{files = files, prefix = "/ui/", exclude = {"item.jsx", "reads.js"}}}, false, allocator)
	testing.expect(t, excluded_ok)
	testing.expect(t, "item.js" not_in excluded[0].files && "reads.js" not_in excluded[0].files)
	testing.expect_value(t, len(excluded[0].files), len(disk[0].files) - 2)
}

@(test)
module_embedded_mounts_refuse_what_a_directory_could_not_hold :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	text :: proc(value: string) -> []u8 {
		return transmute([]u8)value
	}
	ok := []assets.Embedded_File{{"a.js", text("export const a = 1;")}}

	for mount in ([]Module_Mount {
			{prefix = "/ui/"},
			{directory = EMBEDDED_FIXTURE, files = ok, prefix = "/ui/"},
			{files = {{"../a.js", text("1")}}, prefix = "/ui/"},
			{files = {{"/a.js", text("1")}}, prefix = "/ui/"},
			{files = {{"a//b.js", text("1")}}, prefix = "/ui/"},
			{files = {{"", text("1")}}, prefix = "/ui/"},
			{files = {{"a.js", text("1")}, {"a.js", text("2")}}, prefix = "/ui/"},
			{files = {{"a.js", text("1")}, {"a.jsx", text("export default 1")}}, prefix = "/ui/"},
			{files = {{"broken.jsx", text("export default () => <b>")}}, prefix = "/ui/"},
			{files = ok, prefix = "ui"},
		}) {
		for development in ([]bool{false, true}) {
			_, prepared := quiet_prepare({mount}, development, allocator)
			testing.expectf(t, !prepared, "%v prepared (development %v)", mount.files, development)
		}
	}

	big := []assets.Embedded_File{{"a.js", text("export const a = 1;")}, {"b.js", text("export const b = 2;")}}
	for limits in ([]assets.Asset_Limits{{max_file_bytes = 18}, {max_total_bytes = 30}, {max_files = 1}, {max_entries = 1}}) {
		_, prepared := quiet_prepare({{files = big, prefix = "/ui/"}}, false, allocator, limits)
		testing.expectf(t, !prepared, "%v prepared", limits)
	}
	// Hidden names are skipped, as a directory walk skips them.
	hidden, prepared := prepare_module_mounts({{files = {{".cache/a.js", text("1")}, {"b.js", text("2")}}, prefix = "/ui/"}}, false, allocator)
	testing.expect(t, prepared)
	testing.expect_value(t, len(hidden[0].files), 1)
}

// A refused mount logs why; that log is expected here.
quiet_prepare :: proc(
	mounts: []Module_Mount,
	development: bool,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
) -> (
	[]Module_Cache,
	bool,
) {
	context.logger = log.nil_logger()
	return prepare_module_mounts(mounts, development, allocator, limits)
}

// A JSX module left out under isolation still claims its URL, so a JavaScript
// file of the same name is refused in either order instead of serving stale.
@(test)
module_left_out_under_isolation_keeps_its_url :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	text :: proc(value: string) -> []u8 {
		return transmute([]u8)value
	}
	broken := assets.Embedded_File{"foo.jsx", text("export default () => <b>")}
	stale := assets.Embedded_File{"foo.js", text("export default 'stale'")}
	alone, prepared := quiet_prepare({{files = {broken}, prefix = "/ui/", isolate_failures = true}}, false, allocator)
	testing.expect(t, prepared && "foo.js" not_in alone[0].files, "an isolated failure did not leave the module out")
	for files in ([][]assets.Embedded_File{{broken, stale}, {stale, broken}, {broken, broken}}) {
		_, collided := quiet_prepare({{files = files, prefix = "/ui/", isolate_failures = true}}, false, allocator)
		testing.expectf(t, !collided, "%v prepared", files)
	}
}

// Compressed variants only use bytes left after every module is counted.
@(test)
module_mounts_count_every_module_before_any_variant :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	body := strings.repeat("export const answer = 42; // Saba serves modules\n", 80, allocator)
	names := []string{"a.js", "b.js", "c.js", "d.js", "e.js", "f.js"}
	files := make([]assets.Embedded_File, len(names), allocator)

	for name, index in names {
		files[index] = {name, transmute([]u8)body}
	}

	exact := len(names) * len(body)
	caches, ok := prepare_module_mounts({{files = files, prefix = "/m/"}}, false, allocator, {max_total_bytes = exact})
	testing.expect(t, ok)

	if !ok {
		return
	}

	testing.expect_value(t, len(caches[0].files), len(names))

	for _, file in caches[0].files {
		testing.expect(t, file.prepared)
		testing.expect(t, file.brotli.body == nil && file.gzip.body == nil)
	}

	// With room for one more file's variants, the first key in sorted order takes them.
	unlimited, unlimited_ok := prepare_module_mounts({{files = files, prefix = "/m/"}}, false, allocator)
	testing.expect(t, unlimited_ok)
	first := unlimited[0].files["a.js"]
	variants := len(first.brotli.body) + len(first.gzip.body)
	testing.expect(t, variants > 0)
	roomy, roomy_ok := prepare_module_mounts({{files = files, prefix = "/m/"}}, false, allocator, {max_total_bytes = exact + variants})
	testing.expect(t, roomy_ok)

	for key, file in roomy[0].files {
		kept := file.brotli.body != nil || file.gzip.body != nil
		testing.expect_value(t, kept, key == "a.js")
	}
}
