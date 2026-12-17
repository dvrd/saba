package saba_modules

import assets "../assets"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import jsx "../jsx"
import "core:mem"

// A source map names its JavaScript by the module's name plus this suffix.
SOURCE_MAP_SUFFIX :: ".map"

@(private)
Source_Map_Document :: struct {
	version:         int,
	file:            string,
	sources:         []string,
	sources_content: []string `json:"sourcesContent"`,
	names:           []string,
	mappings:        string,
}

@(private)
identity_mappings :: proc(source: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "AAAA")
	for i in 0 ..< len(source) {
		if source[i] == '\n' && i + 1 < len(source) {
			strings.write_string(&b, ";AACA")
		}
	}
	return strings.to_string(b)
}

// The application's browser modules, as input to the page build. A module is
// named by prefix plus its path in the directory, with .jsx, .tsx or .ts named
// .js, and pages import it by that name. Nothing here has a URL of its own: pages are
// served as bundles (see pages.Template_Build), and a module reaches the
// browser only inside one.
Module_Mount :: struct {
	directory: string,
	prefix:    string,
	// Mount-relative files or directories that are not browser modules, for
	// example "server" or "tools/build.js". They are not compiled.
	exclude:   []string,
	// A JSX module that fails to read or compile is logged and left out instead of
	// failing every mount. Pair it with Template_Build.isolate_page_failures,
	// so a page that imports the module answers 503 and the rest still serves.
	isolate_failures: bool,
	// Instead of directory, modules the application holds in memory, named as
	// for an asset mount (see assets.Asset_Mount.files) and borrowed for the
	// server's lifetime. Nothing on disk can change them.
	files:            []assets.Embedded_File,
}

module_excluded :: proc(exclude: []string, relative: string) -> bool {
	for entry in exclude {
		name := strings.trim(entry, "/")
		if name == "" {
			continue
		}
		// Case-insensitive volumes resolve `Server/x.js` to `server/x.js`, so names
		// are compared without regard to case, as jsx_source does for suffixes.
		if strings.equal_fold(relative, name) ||
		   (len(relative) > len(name) && strings.equal_fold(relative[:len(name)], name) && relative[len(name)] == '/') {
			return true
		}
		// A compiled module is addressed as .js and stored as .jsx, .tsx or .ts.
		if suffix := assets.source_suffix(name);
		   suffix != "" &&
		   len(relative) >= 3 &&
		   strings.equal_fold(relative[len(relative) - 3:], ".js") &&
		   strings.equal_fold(relative[:len(relative) - 3], name[:len(name) - len(suffix)]) {
			return true
		}
	}
	return false
}

Module_Cache :: struct {
	mount:    Module_Mount,
	// Each module's JavaScript by its path in the mount, JSX and TypeScript already compiled.
	files:    map[string]string,
	// Modules left out under isolate_failures. They still claim their name, so
	// a collision is refused whatever the walk order.
	left_out: map[string]bool,
}

JSX_RUNTIME_URL :: jsx.JSX_RUNTIME_URL
JSX_RUNTIME :: #load("dom.js", string)
PAGE_ENTRY_URL :: "/__saba/page-entry.js"
PAGE_ENTRY :: #load("page-entry.js", string)
SLIDING_WINDOW_URL :: "/__saba/sliding-window.js"
SLIDING_WINDOW :: #load("sliding-window.js", string)
SLOT_WINDOW_URL :: "/__saba/slot-window.js"
SLOT_WINDOW :: #load("slot-window.js", string)
SCALAR_RECORDS_URL :: "/__saba/scalar-records.js"
SCALAR_RECORDS :: #load("scalar-records.js", string)

HTTP_URL :: "/__saba/http.js"
HTTP :: #load("http.js", string)
DATA_URL :: "/__saba/data.js"
DATA :: #load("data.js", string)
MUTATIONS_URL :: "/__saba/mutations.js"
MUTATIONS :: #load("mutations.js", string)
EDITOR_URL :: "/__saba/editor.js"
EDITOR :: #load("editor.js", string)
ATTACH_URL :: "/__saba/attach.js"
ATTACH :: #load("attach.js", string)

// The framework's own modules, by the name pages import them by. They are
// build input like any application module.
Builtin_Module :: struct {
	url, source: string,
}

BUILTIN_MODULES :: [?]Builtin_Module {
	{JSX_RUNTIME_URL, JSX_RUNTIME},
	{PAGE_ENTRY_URL, PAGE_ENTRY},
	{SLIDING_WINDOW_URL, SLIDING_WINDOW},
	{SLOT_WINDOW_URL, SLOT_WINDOW},
	{SCALAR_RECORDS_URL, SCALAR_RECORDS},
	{HTTP_URL, HTTP},
	{DATA_URL, DATA},
	{MUTATIONS_URL, MUTATIONS},
	{EDITOR_URL, EDITOR},
	{ATTACH_URL, ATTACH},
}

// Reads and compiles every mount into allocator, for one page build. Nothing
// is written into the source tree.
prepare_module_mounts :: proc(
	mounts: []Module_Mount,
	allocator: mem.Allocator,
	// Zero fields select the asset defaults: 16 mounts, 4096 modules, 16384
	// directory entries, 8 MiB per file and 64 MiB retained across all mounts.
	limits := assets.Asset_Limits{},
) -> (
	[]Module_Cache,
	bool,
) {
	l, limits_valid := assets.normalize_limits(limits)
	if !limits_valid {
		log.error("Module limits are invalid")
		return nil, false
	}
	if len(mounts) > l.max_mounts {
		log.errorf("Module mounts exceed the limit of %d: %d", l.max_mounts, len(mounts))
		return nil, false
	}
	prepared, allocation_error := make([]Module_Cache, len(mounts), allocator)
	if allocation_error != nil {
		log.error("Could not allocate module mounts")
		return nil, false
	}
	counts: assets.Asset_Counts
	for mount, index in mounts {
		prefix := mount.prefix
		if prefix == "" {
			prefix = "/"
		}

		if !strings.has_prefix(prefix, "/") || !strings.has_suffix(prefix, "/") {
			log.errorf("Module prefix must start and end with /: %s", prefix)
			return nil, false
		}

		in_memory := len(mount.files) > 0
		if (mount.directory == "") != in_memory {
			log.errorf("Module mount %s needs a directory or in-memory files, not both or neither", prefix)
			return nil, false
		}

		root: string
		if !in_memory {
			error: os.Error
			root, error = root_directory(mount.directory, allocator)

			if error != nil {
				log.errorf("Could not resolve module directory %s: %v", mount.directory, error)
				return nil, false
			}

			info, stat_error := os.stat(root, allocator)

			if stat_error != nil || info.type != .Directory {
				log.errorf("Module directory is unavailable: %s", mount.directory)
				return nil, false
			}
		}

		owned_prefix, clone_error := strings.clone(prefix, allocator)

		if clone_error != nil {
			log.error("Could not copy module prefix")
			return nil, false
		}

		exclude, exclude_error := make([]string, len(mount.exclude), allocator)
		if exclude_error != nil {
			log.error("Could not copy module exclusions")
			return nil, false
		}
		for entry, at in mount.exclude {
			exclude[at], _ = strings.clone(entry, allocator)
		}

		prepared[index].mount = {
			directory        = root,
			prefix           = owned_prefix,
			exclude          = exclude,
			files            = mount.files,
			isolate_failures = mount.isolate_failures,
		}
		if in_memory {
			if !compile_module_files(&prepared[index], allocator, l, &counts) {
				return nil, false
			}
		} else if !compile_module_directory(&prepared[index], allocator, l, &counts) {
			return nil, false
		}
	}
	return prepared, true
}

compile_module_directory :: proc(
	cache: ^Module_Cache,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
	counts: ^assets.Asset_Counts = nil,
) -> bool {
	l, limits_valid := assets.normalize_limits(limits)
	if !limits_valid {
		log.error("Module limits are invalid")
		return false
	}
	local: assets.Asset_Counts
	counts := counts
	if counts == nil {
		counts = &local
	}
	root := cache.mount.directory
	cache.files = make(map[string]string, allocator)
	walker := os.walker_create(root)
	defer os.walker_destroy(&walker)

	for file in os.walker_walk(&walker) {
		counts.entries += 1
		if counts.entries > l.max_entries {
			log.errorf("Module directory %s exceeds the limit of %d entries", root, l.max_entries)
			return false
		}
		if file.type != .Regular {
			continue
		}
		relative := file.fullpath[len(root) + 1:]
		suffix := assets.source_suffix(relative)
		compiled := suffix != ""
		if (!compiled && !strings.has_suffix(relative, ".js")) ||
		   !module_relative_ok(relative) ||
		   module_excluded(cache.mount.exclude, relative) {
			continue
		}
		resolved, found, allowed := module_file(root, relative, allocator)

		if !found || !allowed {
			log.errorf("Module file is unavailable or escapes its directory: %s", relative)
			return false
		}

		url := relative
		if compiled {
			url = fmt.aprintf("%s.js", relative[:len(relative) - len(suffix)], allocator = allocator)
		}

		if _, collision := cache.files[url]; collision || url in cache.left_out {
			log.errorf("Compiled output collides with another module: %s", url)
			return false
		}

		if counts.files == l.max_files {
			log.errorf("Module mounts exceed the limit of %d files at %s", l.max_files, resolved)
			return false
		}
		remaining := l.max_total_bytes - counts.bytes
		source, read := assets.read_limited(resolved, max(1, min(l.max_file_bytes, remaining)), allocator)

		if read.kind != .None {
			if read.kind == .Limit_Exceeded {
				if remaining < l.max_file_bytes {
					log.errorf("Module mounts exceed the limit of %d retained bytes at %s", l.max_total_bytes, resolved)
				} else {
					log.errorf("Module %s exceeds the limit of %d bytes", resolved, l.max_file_bytes)
				}
				return false
			}
			// A compiled source that cannot be read fails only the pages that
			// import it, as one that cannot compile does.
			if compiled && cache.mount.isolate_failures && (read.kind == .Open_Failed || read.kind == .Read_Failed || read.kind == .Size_Changed) {
				log.errorf("Could not read module %s: %v %v; the module is left out", resolved, read.kind, read.io)
				if cache.left_out == nil {
					cache.left_out = make(map[string]bool, allocator)
				}
				cache.left_out[strings.clone(url, allocator)] = true
				continue
			}
			log.errorf("Could not read module %s: %v %v", resolved, read.kind, read.io)
			return false
		}

		if !store_module(cache, url, string(source), resolved, compiled, l, counts, allocator) {
			return false
		}
	}

	if path, error := os.walker_error(&walker); error != nil {
		log.errorf("Could not scan module directory %s: %v", path, error)
		return false
	}

	return true
}

// The in-memory twin of compile_module_directory: the same filter, exclusions,
// collisions, limits and JSX compile. A name no directory walk could yield
// refuses the mount (see assets.embedded_name); hidden names are skipped.
// Plain JavaScript stays the application's bytes, not a copy.
compile_module_files :: proc(
	cache: ^Module_Cache,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
	counts: ^assets.Asset_Counts = nil,
) -> bool {
	l, limits_valid := assets.normalize_limits(limits)
	if !limits_valid {
		log.error("Module limits are invalid")
		return false
	}
	local: assets.Asset_Counts
	counts := counts
	if counts == nil {
		counts = &local
	}
	cache.files = make(map[string]string, allocator)

	for file in cache.mount.files {
		counts.entries += 1
		if counts.entries > l.max_entries {
			log.errorf("Module mount %s exceeds the limit of %d entries", cache.mount.prefix, l.max_entries)
			return false
		}
		relative := file.name
		skip, valid := assets.embedded_name(relative)
		if !valid {
			log.errorf("In-memory module name %q is not a path inside its mount", relative)
			return false
		}
		suffix := assets.source_suffix(relative)
		compiled := suffix != ""
		if skip ||
		   (!compiled && !strings.has_suffix(relative, ".js")) ||
		   module_excluded(cache.mount.exclude, relative) {
			continue
		}

		url := relative
		if compiled {
			url = fmt.aprintf("%s.js", relative[:len(relative) - len(suffix)], allocator = allocator)
		}

		if _, collision := cache.files[url]; collision || url in cache.left_out {
			log.errorf("Module %s is given more than once, or compiled output collides with another module", url)
			return false
		}

		if counts.files == l.max_files {
			log.errorf("Module mounts exceed the limit of %d files at %s", l.max_files, relative)
			return false
		}
		remaining := l.max_total_bytes - counts.bytes
		if len(file.data) > l.max_file_bytes || len(file.data) > remaining {
			if len(file.data) > remaining && remaining < l.max_file_bytes {
				log.errorf("Module mounts exceed the limit of %d retained bytes at %s", l.max_total_bytes, relative)
			} else {
				log.errorf("Module %s exceeds the limit of %d bytes", relative, l.max_file_bytes)
			}
			return false
		}

		if !store_module(cache, url, string(file.data), relative, compiled, l, counts, allocator) {
			return false
		}
	}

	return true
}

// Compiles one admitted source when it is JSX or TypeScript and keeps its
// representation. name is where a diagnostic says the source came from, and
// its suffix selects the language.
@(private)
store_module :: proc(
	cache: ^Module_Cache,
	url, source, name: string,
	compiled: bool,
	l: assets.Asset_Limits,
	counts: ^assets.Asset_Counts,
	allocator: mem.Allocator,
) -> bool {
	remaining := l.max_total_bytes - counts.bytes
	output := source

	if compiled {
		javascript, transform_error := transform_jsx(output, name, allocator)

		if transform_error.message != "" {
			log.errorf(
				"%s:%d:%d: %s%s",
				transform_error.file,
				transform_error.line,
				transform_error.column,
				transform_error.message,
				"; the module is left out" if cache.mount.isolate_failures else "",
			)
			// Left out, the module fails only the pages that import it.
			if cache.mount.isolate_failures {
				if cache.left_out == nil {
					cache.left_out = make(map[string]bool, allocator)
				}
				cache.left_out[strings.clone(url, allocator)] = true
				return true
			}
			return false
		}

		output = javascript
	}

	if len(output) > remaining {
		log.errorf("Module mounts exceed the limit of %d retained bytes at %s", l.max_total_bytes, name)
		return false
	}

	key, key_error := strings.clone(url, allocator)

	if key_error != nil {
		log.error("Could not copy module URL")
		return false
	}

	cache.files[key] = output
	counts.files += 1
	counts.bytes += len(output)
	return true
}

transform_jsx :: jsx.transform_jsx


