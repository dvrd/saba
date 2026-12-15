package saba_modules

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

MOUNT_WIDGET :: "const label = 'one';\nexport const view = <b>{label}</b>;\nexport const after = 2;\n"

// A component is compiled and named as .js; its JSX source is not kept.
@(test)
module_mounts_compile_components_under_their_js_name :: proc(t: ^testing.T) {
	directory, made := os.make_directory_temp("", "saba-module-compile-*", context.allocator)
	assert(made == nil)
	defer delete(directory)
	defer os.remove_all(directory)
	assert(os.write_entire_file(fmt.tprintf("%s/widget.jsx", directory), MOUNT_WIDGET) == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	mounts, prepared := prepare_module_mounts({{directory = directory, prefix = "/js/"}}, allocator)
	if !testing.expect(t, prepared) {
		return
	}
	code, compiled := mounts[0].files["widget.js"]
	testing.expect(t, compiled, "the component was not compiled under its .js name")
	testing.expect(t, "widget.jsx" not_in mounts[0].files)
	testing.expectf(t, !strings.contains(code, "<b>{label}</b>"), "the JSX was kept: %s", code)
	testing.expect(t, strings.contains(code, "export const after = 2;"))
}

// A link inside a module directory cannot bring a file from outside it into
// the build: the mount is refused.
@(test)
module_mounts_stay_inside_their_directory :: proc(t: ^testing.T) {
	work, made := os.make_directory_temp("", "saba-module-escape-*", context.allocator)
	assert(made == nil)
	defer delete(work)
	defer os.remove_all(work)
	root := fmt.tprintf("%s/root", work)
	assert(os.make_directory(root) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/secret.js", work), "export const secret = 'outside'") == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/inside.js", root), "export const inside = 1") == nil)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	inside, prepared := prepare_module_mounts({{directory = root, prefix = "/js/"}}, allocator)
	testing.expect(t, prepared && "inside.js" in inside[0].files)
	assert(os.symlink(fmt.tprintf("%s/secret.js", work), fmt.tprintf("%s/escape.js", root)) == nil)
	{
		context.logger = log.nil_logger() // The refusal is logged.
		mounts, escaped_ok := prepare_module_mounts({{directory = root, prefix = "/js/"}}, allocator)
		testing.expect(t, !escaped_ok || "escape.js" not_in mounts[0].files, "a link brought a file from outside the mount")
	}
}
