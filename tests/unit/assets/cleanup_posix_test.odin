#+build darwin,linux
package saba_assets

import core "../core"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Other tests open and close descriptors on their own threads, so only the
// descriptors open on this test's files are counted.
asset_count_fds :: proc(paths: []string) -> int {
	owned := make([]posix.stat_t, len(paths), context.temp_allocator)

	for path, i in paths {
		name := strings.clone_to_cstring(path, context.temp_allocator)
		assert(posix.stat(name, &owned[i]) == .OK)
	}

	count := 0

	for fd in 0 ..< 4096 {
		info: posix.stat_t

		if posix.fstat(posix.FD(fd), &info) != .OK {
			continue
		}

		for file in owned {
			if info.st_dev == file.st_dev && info.st_ino == file.st_ino {
				count += 1
				break
			}
		}
	}

	return count
}

@(test)
asset_early_failure_closes_directory_files_and_iterators :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	assert(os.make_directory(fmt.tprintf("%s/sub", directory)) == nil)
	asset_test_write(directory, "sub/a", "large-body")
	asset_test_write(directory, "sub/b", "body")
	owned := []string {
		directory,
		fmt.tprintf("%s/sub", directory),
		fmt.tprintf("%s/sub/a", directory),
		fmt.tprintf("%s/sub/b", directory),
	}

	for _ in 0 ..< 32 {
		output, failure := prepare_assets_bounded({{directory = directory}}, {max_file_bytes = 1}, context.allocator)
		testing.expect_value(t, failure.kind, .File_Bytes)
		testing.expect(t, output == nil)
		output, failure = prepare_assets_bounded({{directory = directory}}, {max_entries = 1}, context.allocator)
		testing.expect_value(t, failure.kind, .Entry_Limit)
		testing.expect(t, output == nil)
	}

	testing.expect_value(t, asset_count_fds(owned), 0)
}

@(test)
asset_symlinks_cannot_escape_a_mount :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	outside := asset_test_directory()
	defer delete(outside)
	defer os.remove_all(outside)
	asset_test_write(outside, "secret.txt", "private")
	assert(os.symlink(fmt.tprintf("%s/secret.txt", outside), fmt.tprintf("%s/link.txt", directory)) == nil)
	caches, error := prepare_assets_bounded({{directory = directory}}, {}, context.allocator)
	assert(error.kind == .None)
	defer destroy_assets(&caches, context.allocator)
	testing.expect_value(t, len(caches[0].files), 0)
	request := Request {
		allocator = context.temp_allocator,
		method    = "GET",
		path      = "/assets/link.txt",
	}

	response, matched := serve_assets(&request, caches, true)
	testing.expect(t, matched)
	testing.expect_value(t, response.status, .Not_Found)
}

// The fd path, not the string module_file checked, has to stay inside the root.
// A link to another file in the root is that file. A link out of the root is not.
@(test)
contained_file_is_the_inode_inside_the_root :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	root, root_error := root_directory(directory, context.temp_allocator)
	testing.expect(t, root_error == nil)
	asset_test_write(directory, "plain.txt", "plain")
	assert(os.make_directory(fmt.tprintf("%s/sub", directory)) == nil)
	asset_test_write(directory, "sub/target.txt", "inside")
	assert(os.symlink("sub/target.txt", fmt.tprintf("%s/link.txt", directory)) == nil)
	outside := asset_test_directory()
	defer delete(outside)
	defer os.remove_all(outside)
	asset_test_write(outside, "secret.txt", "outside")
	assert(os.symlink(fmt.tprintf("%s/secret.txt", outside), fmt.tprintf("%s/escape.txt", directory)) == nil)

	plain, plain_error := read_limited(fmt.tprintf("%s/plain.txt", root), 64, root = root)
	testing.expect_value(t, plain_error.kind, .None)
	testing.expect_value(t, string(plain), "plain")
	delete(plain)

	linked, link_error := read_limited(fmt.tprintf("%s/link.txt", root), 64, root = root)
	testing.expect_value(t, link_error.kind, .None)
	testing.expect_value(t, string(linked), "inside")
	delete(linked)

	escaped, escape_error := read_limited(fmt.tprintf("%s/escape.txt", root), 64, root = root)
	testing.expect_value(t, escape_error.kind, .Invalid_Input)
	testing.expect(t, escaped == nil)

	request := Request {
		allocator = context.temp_allocator,
		method    = "GET",
	}
	served := serve_file_stream(&request, root, "plain.txt")
	testing.expect_value(t, served.status, core.HTTP_Status.OK)
	testing.expect_value(t, served.stream.content_length, i64(len("plain")))
	core.discard_response(&served)
	core.discard_response(&served)
	followed := serve_file_stream(&request, root, "link.txt")
	testing.expect_value(t, followed.status, core.HTTP_Status.OK)
	testing.expect_value(t, followed.stream.content_length, i64(len("inside")))
	core.discard_response(&followed)
	core.discard_response(&followed)
	refused := serve_file_stream(&request, root, "escape.txt")
	testing.expect_value(t, refused.status, core.HTTP_Status.Not_Found)
	core.discard_response(&refused)
}
