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

// Open the path module_file already checked. The open is non-blocking so a FIFO
// planted in that window cannot stall a worker, and the fd is kept only when
// fstat says it is a regular file whose own path is still inside root. F_GETPATH
// (Darwin) or /proc/self/fd (Linux) supplies that path; the string passed to
// open is not it. An in-root symlink stays open: its fd path is the target,
// which module_file would have allowed, so the last component is followed.
// The caller owns the returned handle. Any failure closes it.
open_contained :: proc(root, path: string) -> (file: ^os.File, error: os.Error, allowed: bool) {
	trimmed := strings.trim_right(root, "/")
	if trimmed == "" {
		return
	}

	opened, open_error := os.open(path, {.Read, .Non_Blocking})
	if open_error != nil {
		return nil, open_error, false
	}

	stat: posix.stat_t
	if posix.fstat(posix.FD(os.fd(opened)), &stat) != .OK || !posix.S_ISREG(stat.st_mode) {
		os.close(opened)
		return nil, nil, false
	}

	if !fd_path_in_root(opened, trimmed) {
		os.close(opened)
		return nil, nil, false
	}

	return opened, nil, true
}

// Same prefix module_file requires: root without trailing slashes, then '/'.
fd_path_in_root :: proc(file: ^os.File, trimmed: string) -> bool {
	prefix := fmt.tprintf("%s/", trimmed)

	when ODIN_OS == .Darwin {
		// Not declared by core:sys/posix. Darwin <sys/fcntl.h> and
		// core/os/file_posix_darwin.odin both use 50.
		F_GETPATH :: 50
		buf: [posix.PATH_MAX]byte
		if posix.fcntl(posix.FD(os.fd(file)), posix.FCNTL_Cmd(F_GETPATH), &buf) != 0 || buf[0] == 0 {
			return false
		}
		n := 0
		for n < len(buf) && buf[n] != 0 {
			n += 1
		}
		if n == 0 || n == len(buf) {
			return false
		}
		return strings.has_prefix(string(buf[:n]), prefix)
	} else when ODIN_OS == .Linux {
		link := fmt.tprintf("/proc/self/fd/%d", int(os.fd(file)))
		name := strings.clone_to_cstring(link, context.temp_allocator)
		buf: [posix.PATH_MAX]byte
		size := posix.readlink(name, raw_data(buf[:]), uint(len(buf)))
		if size < 1 || int(size) >= len(buf) {
			return false
		}
		return strings.has_prefix(string(buf[:size]), prefix)
	} else {
		#panic("open_contained reads an fd path on Darwin and Linux only")
	}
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

// The suffix of a source Saba compiles to a module, addressed with .js in its
// place: ".jsx", ".tsx" or ".ts", or "" for any other file. A ".d.ts" file
// holds only declarations and compiles to nothing; see compiled_source.
// Case-insensitive volumes resolve `page.JSX` to `page.jsx`, so the suffix is
// compared without regard to case.
source_suffix :: proc(path: string) -> string {
	if type_declarations(path) {
		return ""
	}
	for suffix in ([]string{".jsx", ".tsx", ".ts"}) {
		if len(path) >= len(suffix) && strings.equal_fold(path[len(path) - len(suffix):], suffix) {
			return suffix
		}
	}
	return ""
}

type_declarations :: proc(path: string) -> bool {
	return len(path) >= 5 && strings.equal_fold(path[len(path) - 5:], ".d.ts")
}

// Component and TypeScript sources, declarations included, never leave a mount.
compiled_source :: proc(path: string) -> bool {
	return source_suffix(path) != "" || type_declarations(path)
}

// A name in an application's in-memory file list, held to what a directory walk
// yields. A hidden segment is skipped, as a walk's dotfiles are, so a
// `#load_directory` list may carry a .DS_Store. A name no walk could produce
// (empty, absolute, an empty, `.` or `..` segment, or a character
// module_relative_ok refuses) is invalid and refuses the mount, rather than
// vanishing the way an unreadable disk name does.
embedded_name :: proc(name: string) -> (skip, valid: bool) {
	if name == "" || len(name) > 4096 || name[0] == '/' || name[len(name) - 1] == '/' {
		return false, false
	}

	for c in name {
		if c < 32 || c == 127 || c == '\\' || c == ':' {
			return false, false
		}
	}

	remaining := name

	for segment in strings.split_iterator(&remaining, "/") {
		if segment == "" || segment == "." || segment == ".." {
			return false, false
		}

		if strings.has_prefix(segment, ".") {
			skip = true
		}
	}

	return skip, true
}
