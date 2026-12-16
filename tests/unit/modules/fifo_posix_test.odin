#+build darwin,linux
package saba_modules

import "core:log"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

Fifo_Mount :: struct {
	directory: string,
	prepared:  bool,
	files:     map[string]string,
	done:      sync.Sema,
}

@(test)
fifo_module_is_refused_without_opening_it :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	temporary, made := os.make_directory_temp("", "saba-modules-*", context.allocator)
	assert(made == nil)
	defer delete(temporary)
	defer os.remove_all(temporary)
	// The temporary directory can sit behind a link (/var on Darwin). Use its
	// resolved path so each lookup passes containment and reaches the type check.
	directory, resolved := filepath.abs(temporary, context.allocator)
	assert(resolved == nil)
	defer delete(directory)
	_, refused_root := root_directory("/", context.temp_allocator)
	testing.expect(t, refused_root != nil)
	_, found, allowed := module_file("/", "etc/passwd", context.temp_allocator)
	testing.expect(t, !found && !allowed)

	test_root := fmt.tprintf("%s/root", directory)
	assert(os.make_directory(test_root) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/inside.txt", test_root), "inside") == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/outside.txt", directory), "outside") == nil)
	resolved_root, root_error := root_directory(test_root, context.temp_allocator)
	testing.expect(t, root_error == nil)
	_, found, allowed = module_file(resolved_root, "inside.txt", context.temp_allocator)
	testing.expect(t, found && allowed)
	_, found, allowed = module_file(resolved_root, "../outside.txt", context.temp_allocator)
	testing.expect(t, !found && !allowed)
	fifo := fmt.aprintf("%s/pipe.js", directory)
	defer delete(fifo)
	assert(posix.mkfifo(strings.clone_to_cstring(fifo, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
	source := fmt.tprintf("%s/source.jsx", directory)
	assert(posix.mkfifo(strings.clone_to_cstring(source, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
	assert(os.symlink(fifo, fmt.tprintf("%s/link.js", directory)) == nil)
	assert(os.write_entire_file(fmt.tprintf("%s/plain.js", directory), "export const plain = 1;") == nil)

	// Preparing the mount never opens a FIFO, so it finishes without a writer.
	// It runs on another thread; a writer opened afterwards releases a stuck read.
	mount := Fifo_Mount{directory = directory}
	worker := thread.create_and_start_with_poly_data(&mount, proc(m: ^Fifo_Mount) {
		context.logger = log.nil_logger()
		mounts, prepared := prepare_module_mounts({{directory = m.directory, prefix = "/"}}, context.temp_allocator)
		m.prepared = prepared
		if prepared {
			m.files = mounts[0].files
		}
		sync.sema_post(&m.done)
	})
	prompt := sync.sema_wait_with_timeout(&mount.done, 2 * time.Second)
	if !prompt {
		for path in ([]string{fifo, source}) {
			writer := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .NONBLOCK})
			if writer >= 0 {
				posix.close(writer)
			}
		}
		sync.sema_wait(&mount.done)
	}
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, prompt, "preparing the mount waited on a FIFO")
	if testing.expect(t, mount.prepared, "a FIFO stopped the mount") {
		testing.expect(t, "plain.js" in mount.files)
		for name in ([]string{"pipe.js", "link.js", "source.js"}) {
			testing.expectf(t, name not_in mount.files, "%s reached the build", name)
		}
	}

	_, refused := root_directory(fifo, context.temp_allocator)
	testing.expect(t, refused != nil)
}
