package saba_assets

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

// Resolve links before reading so a directory mount cannot expose files outside
// its root. The returned path and stat storage belong to the request allocator.
module_file :: proc(root, relative: string, allocator: mem.Allocator) -> (path: string, found, allowed: bool) {
	if strings.trim_right(root, "/") == "" {
		return "", false, false
	}

	joined := fmt.tprintf("%s/%s", root, relative)
	kind := entry_type(joined)

	if kind != .Regular && kind != .Directory {
		return "", false, true
	}

	resolved, error := filepath.abs(joined, allocator)

	if error != nil {
		return "", false, true
	}

	if !strings.has_prefix(resolved, fmt.tprintf("%s/", strings.trim_right(root, "/"))) {
		return "", false, false
	}

	return resolved, kind == .Regular, true
}

// Resolving a path can open it: realpath does on Darwin, and so does os.stat
// there. A FIFO then waits for a writer and a device answers the open. lstat(2)
// and stat(2) name the entry without opening it, so only a regular file or a
// directory, reached directly or through symbolic links, goes on to be resolved.
// A link is followed here only to learn its target's type; the resolved path is
// still held to its caller's containment check. Anything else is .Undetermined.
entry_type :: proc(path: string) -> os.File_Type {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t

	if posix.lstat(name, &info) != .OK {
		return .Undetermined
	}

	if posix.S_ISLNK(info.st_mode) && posix.stat(name, &info) != .OK {
		return .Undetermined
	}

	switch {
	case posix.S_ISREG(info.st_mode):
		return .Regular
	case posix.S_ISDIR(info.st_mode):
		return .Directory
	}

	return .Undetermined
}

// The absolute path of a configured root, refused like module_file refuses an
// entry when it is not a directory, so resolving it never opens a FIFO.
root_directory :: proc(directory: string, allocator: mem.Allocator) -> (string, os.Error) {
	if entry_type(directory) != .Directory {
		return "", .Invalid_Dir
	}

	absolute, error := filepath.abs(directory, allocator)
	if error != nil {
		return "", error
	}

	if absolute == "/" || strings.trim_right(absolute, "/") == "" {
		return "", .Invalid_Dir
	}

	return absolute, nil
}

module_relative_ok :: proc(relative: string) -> bool {
	for c in relative {
		if c < 32 || c == 127 || c == '\\' || c == ':' {
			return false
		}
	}

	remaining := relative

	for segment in strings.split_iterator(&remaining, "/") {
		if segment == "" || strings.has_prefix(segment, ".") {
			return false
		}
	}

	return true
}

// Component sources never leave a mount. Case-insensitive volumes resolve
// `page.JSX` to `page.jsx`, so the suffix is compared without regard to case.
jsx_source :: proc(path: string) -> bool {
	return len(path) >= 4 && strings.equal_fold(path[len(path) - 4:], ".jsx")
}
