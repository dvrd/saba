package saba_modules

import assets "../assets"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"

// The runner copies this file into src/modules of a copy of the checkout, so
// the fixture is two directories up, both for #load_directory and on disk.
EMBEDDED_FIXTURE :: #directory + "/../../tests/fixtures/ui"

// What #load_directory embeds compiles exactly as the directory it came from,
// and exclusions apply to it the same way.
@(test)
module_mounts_compile_embedded_files_as_from_disk :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	files: []assets.Embedded_File = #load_directory("../../tests/fixtures/ui")

	disk, disk_ok := prepare_module_mounts({{directory = EMBEDDED_FIXTURE, prefix = "/ui/"}}, allocator)
	memory, memory_ok := prepare_module_mounts({{files = files, prefix = "/ui/"}}, allocator)
	if !testing.expect(t, disk_ok && memory_ok) {
		return
	}
	testing.expect(t, len(disk[0].files) > 10)
	testing.expect_value(t, len(memory[0].files), len(disk[0].files))
	for key, code in disk[0].files {
		testing.expectf(t, memory[0].files[key] == code, "%s compiles differently from memory", key)
	}
	testing.expect(t, "item.js" in disk[0].files && "item.jsx" not_in disk[0].files)

	excluded, excluded_ok := prepare_module_mounts({{files = files, prefix = "/ui/", exclude = {"item.jsx", "data.js"}}}, allocator)
	testing.expect(t, excluded_ok)
	testing.expect(t, "item.js" not_in excluded[0].files && "data.js" not_in excluded[0].files)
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
			{files = {{"a.jsx", text("export default 1")}, {"a.tsx", text("export default 1")}}, prefix = "/ui/"},
			{files = {{"a.ts", text("export const a: number = 1")}, {"a.js", text("1")}}, prefix = "/ui/"},
			{files = {{"broken.tsx", text("export default (): number => <b>")}}, prefix = "/ui/"},
			{files = {{"broken.jsx", text("export default () => <b>")}}, prefix = "/ui/"},
			{files = ok, prefix = "ui"},
		}) {
		_, prepared := quiet_prepare({mount}, allocator)
		testing.expectf(t, !prepared, "%v prepared", mount.files)
	}

	big := []assets.Embedded_File{{"a.js", text("export const a = 1;")}, {"b.js", text("export const b = 2;")}}
	for limits in ([]assets.Asset_Limits{{max_file_bytes = 18}, {max_total_bytes = 30}, {max_files = 1}, {max_entries = 1}}) {
		_, prepared := quiet_prepare({{files = big, prefix = "/ui/"}}, allocator, limits)
		testing.expectf(t, !prepared, "%v prepared", limits)
	}
	// Hidden names are skipped, as a directory walk skips them.
	hidden, prepared := prepare_module_mounts({{files = {{".cache/a.js", text("1")}, {"b.js", text("2")}}, prefix = "/ui/"}}, allocator)
	testing.expect(t, prepared)
	testing.expect_value(t, len(hidden[0].files), 1)
}

// A refused mount logs why; that log is expected here.
quiet_prepare :: proc(
	mounts: []Module_Mount,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
) -> (
	[]Module_Cache,
	bool,
) {
	context.logger = log.nil_logger()
	return prepare_module_mounts(mounts, allocator, limits)
}

// A JSX module left out under isolation still claims its name, so a JavaScript
// file of the same name is refused in either order instead of building stale.
@(test)
module_left_out_under_isolation_keeps_its_name :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	text :: proc(value: string) -> []u8 {
		return transmute([]u8)value
	}
	broken := assets.Embedded_File{"foo.jsx", text("export default () => <b>")}
	stale := assets.Embedded_File{"foo.js", text("export default 'stale'")}
	alone, prepared := quiet_prepare({{files = {broken}, prefix = "/ui/", isolate_failures = true}}, allocator)
	testing.expect(t, prepared && "foo.js" not_in alone[0].files, "an isolated failure did not leave the module out")
	for files in ([][]assets.Embedded_File{{broken, stale}, {stale, broken}, {broken, broken}}) {
		_, collided := quiet_prepare({{files = files, prefix = "/ui/", isolate_failures = true}}, allocator)
		testing.expectf(t, !collided, "%v prepared", files)
	}
}

// TypeScript sources load under .js like JSX; declarations hold nothing to load.
@(test)
module_mounts_compile_typescript_sources :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	text :: proc(value: string) -> []u8 {
		return transmute([]u8)value
	}
	files := []assets.Embedded_File {
		{"view.tsx", text("import { label } from './label.js';\nexport default (props: {n: number}) => <b>{label(props.n)}</b>;")},
		{"label.ts", text("export const label = (n: number): string => `#${n}`;")},
		{"types.d.ts", text("declare const nothing: number;")},
	}
	mounts, prepared := prepare_module_mounts({{files = files, prefix = "/ui/"}}, allocator)
	if !testing.expect(t, prepared) {
		return
	}
	testing.expect_value(t, len(mounts[0].files), 2)
	testing.expect_value(t, mounts[0].files["label.js"], "export const label = (n) => `#${n}`;\n")
	view := mounts[0].files["view.js"]
	testing.expect(t, strings.contains(view, "__saba_jsx(\"b\"") && !strings.contains(view, "number"))
	excluded, excluded_ok := prepare_module_mounts({{files = files, prefix = "/ui/", exclude = {"label.ts"}}}, allocator)
	testing.expect(t, excluded_ok && "label.js" not_in excluded[0].files)
}
