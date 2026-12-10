#+build darwin,linux
package saba_modules

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Under isolate_failures a JSX module that cannot be read is left out like one
// that cannot compile; without it the mount refuses to start.
@(test)
module_unreadable_jsx_is_left_out_under_isolation :: proc(t: ^testing.T) {
	if posix.getuid() == 0 {
		log.warn("running as root; permissions do not apply")
		return
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)

	temporary, made := os.make_directory_temp("", "saba-modules-unreadable-*", context.allocator)
	assert(made == nil)
	defer delete(temporary)
	defer os.remove_all(temporary)
	directory, resolved := filepath.abs(temporary, context.allocator)
	assert(resolved == nil)
	defer delete(directory)

	bad := fmt.aprintf("%s/bad.jsx", directory)
	defer delete(bad)
	assert(os.write_entire_file(fmt.tprintf("%s/ok.js", directory), "export const ok = 1;") == nil)
	assert(os.write_entire_file(bad, "export default () => null;") == nil)
	path := strings.clone_to_cstring(bad, context.temp_allocator)
	testing.expect(t, posix.chmod(path, {}) == .OK, "could not remove permissions")
	defer posix.chmod(path, {.IRUSR, .IWUSR})

	caches, prepared := quiet_prepare({{directory = directory, prefix = "/ui/", isolate_failures = true}}, false, allocator)
	testing.expect(t, prepared, "an unreadable JSX module stopped the mount under isolation")
	if prepared {
		testing.expect(t, "ok.js" in caches[0].files, "the readable module was not served")
		testing.expect(t, "bad.js" not_in caches[0].files, "the unreadable module was served")
		testing.expect(t, caches[0].left_out["bad.js"], "the unreadable module was not recorded as left out")
	}

	_, strict := quiet_prepare({{directory = directory, prefix = "/ui/"}}, false, allocator)
	testing.expect(t, !strict, "an unreadable JSX module did not stop the mount without isolation")
}
