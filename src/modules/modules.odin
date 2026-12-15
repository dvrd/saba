package saba_modules

import assets "../assets"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:path/slashpath"
import "core:strings"
import jsx "../jsx"
import "core:mem"
import core "../core"
import rt "base:runtime"
import "core:sync"

// Mounts an entire module directory. Development transforms JSX on request;
// production file-only callers may serve already generated JavaScript. Server
// module mounts use the startup cache for production JSX automatically.
// matched is false for requests outside the mount or for non-module assets.
serve_modules :: proc(
	request: ^Request,
	directory: string,
	prefix := "/",
	development := false,
	exclude: []string = nil,
) -> (
	response: Response,
	matched: bool,
) {
	relative, response_error, module_matched := module_request(request, prefix, development)
	if !module_matched {
		return {}, false
	}
	if response_error || module_excluded(exclude, relative) {
		return not_found(request), true
	}
	root, root_error := root_directory(directory, request.allocator)
	if root_error != nil {
		log.errorf("Could not resolve module directory %s: %v", directory, root_error)
		return Response{status = .Internal_Server_Error}, true
	}
	return read_module(request, root, relative, development), true
}

read_module :: proc(request: ^Request, root, relative: string, development: bool) -> Response {
	if development && strings.has_suffix(relative, SOURCE_MAP_SUFFIX) {
		return read_module_map(request, root, relative)
	}
	javascript, has_javascript, javascript_allowed := module_file(root, relative, request.allocator)
	if !javascript_allowed {
		return not_found(request)
	}
	if development {
		source, has_source, source_allowed := module_file(
			root,
			fmt.tprintf("%s.jsx", relative[:len(relative) - len(".js")]),
			request.allocator,
		)
		if !source_allowed {
			return not_found(request)
		}

		if has_source && has_javascript {
			log.errorf("JSX output collides with an existing JavaScript file: %s", relative)
			return Response{status = .Internal_Server_Error}
		}

		if has_source {
			// The client sees the mount-relative name; the log keeps the full path.
			return serve_jsx(
				request,
				source,
				fmt.tprintf("%s.jsx", relative[:len(relative) - len(".js")]),
				fmt.tprintf("%s%s", slashpath.base(relative), SOURCE_MAP_SUFFIX),
			)
		}
	}
	if !has_javascript {
		return not_found(request)
	}
	body, read := assets.read_limited(javascript, assets.DEFAULT_ASSET_LIMITS.max_file_bytes, request.allocator)
	if read.kind != .None {
		log.errorf("Could not read module %s: %v %v", javascript, read.kind, read.io)
		return Response{status = .Internal_Server_Error}
	}
	return assets.representation_response(request, body, "text/javascript; charset=utf-8", development)
}

// `display` names the source in the diagnostic sent to the browser. It defaults
// to the file's base name so a filesystem layout never reaches a client. A
// non-empty source_map_url ends the module with a sourceMappingURL comment that
// names it; development passes the module's own name plus ".map".
serve_jsx :: proc(request: ^Request, source_path: string, display := "", source_map_url := "") -> Response {
	source, read := assets.read_limited(source_path, assets.DEFAULT_ASSET_LIMITS.max_file_bytes, request.allocator)

	if read.kind != .None {
		log.errorf("Could not read JSX module %s: %v %v", source_path, read.kind, read.io)
		return Response{status = .Internal_Server_Error}
	}

	output, error := transform_jsx(string(source), source_path, request.allocator)

	if error.message != "" {
		shown := display
		if shown == "" {
			shown = filepath.base(source_path)
		}
		log.errorf("%s:%d:%d: %s", error.file, error.line, error.column, error.message)
		message := fmt.aprintf("%s:%d:%d: %s", shown, error.line, error.column, error.message, allocator = request.allocator)
		return make_response(
			request,
			.Internal_Server_Error,
			{{"Content-Type", "text/plain; charset=utf-8"}, {"Cache-Control", "no-store"}, assets.NOSNIFF},
			transmute([]u8)message,
		)
	}

	if source_map_url != "" {
		output = fmt.aprintf("%s\n//# sourceMappingURL=%s\n", output, source_map_url, allocator = request.allocator)
	}

	return assets.representation_response(request, transmute([]u8)output, "text/javascript; charset=utf-8", true)
}

// A development module compiled from JSX names its map as `<module>.js.map`
// beside itself. Production never serves or advertises one.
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

// The map for a development module, compiled again from its JSX source. file and
// sources are bare names, relative to the map's own URL, so no filesystem path
// reaches the browser. The source is embedded because the module route never
// serves .jsx. A module written as JavaScript keeps its own map file, if any.
read_module_map :: proc(request: ^Request, root, relative: string) -> Response {
	module := relative[:len(relative) - len(SOURCE_MAP_SUFFIX)]
	stem := module[:len(module) - len(".js")]
	source_path, has_source, source_allowed := module_file(root, fmt.tprintf("%s.jsx", stem), request.allocator)
	if !source_allowed {
		return not_found(request)
	}
	if !has_source {
		path, found, allowed := module_file(root, relative, request.allocator)
		if !found || !allowed {
			return not_found(request)
		}
		body, read := assets.read_limited(path, assets.DEFAULT_ASSET_LIMITS.max_file_bytes, request.allocator)
		if read.kind != .None {
			log.errorf("Could not read source map %s: %v %v", path, read.kind, read.io)
			return Response{status = .Internal_Server_Error}
		}
		return assets.representation_response(request, body, "application/json; charset=utf-8", true)
	}
	source, read := assets.read_limited(source_path, assets.DEFAULT_ASSET_LIMITS.max_file_bytes, request.allocator)
	if read.kind != .None {
		log.errorf("Could not read JSX module %s: %v %v", source_path, read.kind, read.io)
		return Response{status = .Internal_Server_Error}
	}
	compiled: jsx.Source_Map
	_, error := transform_jsx(string(source), source_path, request.allocator, &compiled)
	if error.message != "" {
		// The module request reports the diagnostic; a map has nothing to describe.
		return not_found(request)
	}
	body, ok := source_map_document(compiled, string(source), module, fmt.tprintf("%s.jsx", stem), request.allocator)
	if !ok {
		return Response{status = .Internal_Server_Error}
	}
	return assets.representation_response(request, transmute([]u8)body, "application/json; charset=utf-8", true)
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

// One mount can expose a whole web root or a component subtree.
Module_Mount :: struct {
	directory: string,
	prefix:    string,
	// Mount-relative files or directories that are not browser modules, for
	// example "server" or "tools/build.js". They are neither compiled nor served.
	exclude:   []string,
	// A JSX module that fails to read or compile is logged and left out instead of
	// failing every mount. Pair it with Template_Build.isolate_page_failures,
	// so a page that imports the module answers 503 and the rest still serves.
	isolate_failures: bool,
	// Instead of directory, modules the application holds in memory, named as
	// for an asset mount (see assets.Asset_Mount.files) and borrowed for the
	// server's lifetime. They are compiled at startup in development as well,
	// and served from that build: nothing on disk can change them, and
	// development serves no source maps for them.
	files:            []assets.Embedded_File,
}

module_excluded :: proc(exclude: []string, relative: string) -> bool {
	relative := relative
	// A development map belongs to its module and is excluded with it.
	if strings.has_suffix(relative, ".js.map") {
		relative = relative[:len(relative) - len(SOURCE_MAP_SUFFIX)]
	}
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
		// A compiled component is addressed as .js and stored as .jsx.
		if len(name) >= 4 &&
		   len(relative) >= 3 &&
		   strings.equal_fold(name[len(name) - 4:], ".jsx") &&
		   strings.equal_fold(relative[len(relative) - 3:], ".js") &&
		   strings.equal_fold(relative[:len(relative) - 3], name[:len(name) - 4]) {
			return true
		}
	}
	return false
}

Module_Cache :: struct {
	mount:    Module_Mount,
	files:    map[string]assets.Prepared_Representation,
	// URLs of JSX modules left out under isolate_failures. They still claim
	// their URL, so a collision is refused whatever the walk order.
	left_out: map[string]bool,
}

serve_prepared_modules :: proc(request: ^Request, mounts: []Module_Cache, development: bool) -> (Response, bool) {
	for &mount in mounts {
		if development && mount.mount.directory != "" {
			if response, matched := serve_modules(request, mount.mount.directory, mount.mount.prefix, true, mount.mount.exclude); matched {
				return response, true
			}
			continue
		}

		if response, matched := prepared_module_response(request, &mount); matched {
			return response, true
		}
	}

	return {}, false
}

// A module from the startup build: every production mount, and a development
// mount of files held in memory.
prepared_module_response :: proc(request: ^Request, mount: ^Module_Cache) -> (Response, bool) {
	relative, invalid, matched := module_request(request, mount.mount.prefix)
	if !matched {
		return {}, false
	}
	if invalid {
		return not_found(request), true
	}
	prepared, found := mount.files[relative]
	if !found {
		return not_found(request), true
	}
	return assets.prepared_representation_response(request, &prepared), true
}

// maps also matches `<module>.js.map`, which only the development route serves.
module_request :: proc(request: ^Request, prefix: string, maps := false) -> (path: string, invalid, matched: bool) {
	if (request.method != "GET" && request.method != "HEAD") ||
	   !strings.has_prefix(prefix, "/") ||
	   !strings.has_suffix(prefix, "/") ||
	   !strings.has_prefix(request.path, prefix) {
		return
	}

	relative, decoded := net.percent_decode(request.path[len(prefix):], request.allocator)
	if !decoded {
		return "", true, true
	}
	if !strings.has_suffix(relative, ".js") &&
	   !strings.has_suffix(relative, ".jsx") &&
	   !(maps && strings.has_suffix(relative, ".js.map")) {
		return "", false, false
	}
	if strings.has_suffix(relative, ".jsx") || !module_relative_ok(relative) {
		return "", true, true
	}

	return relative, false, true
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

// The framework modules every legacy page may request by a fixed URL. Their
// validators and encoded variants are computed once per process, not per request.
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

@(private)
builtin_prepared: [len(BUILTIN_MODULES)]assets.Prepared_Representation
@(private)
builtin_once: sync.Once

// Idempotent and safe from any thread. The application prepares before
// listening; a direct caller prepares on its first request instead.
prepare_builtin_modules :: proc() {
	sync.once_do(&builtin_once, proc() {
		// Process-lifetime storage, deliberately outside any request or build arena.
		batch: [len(BUILTIN_MODULES)]^assets.Prepared_Representation
		for module, index in BUILTIN_MODULES {
			builtin_prepared[index] = assets.prepare_representation(
				transmute([]u8)module.source,
				"text/javascript; charset=utf-8",
			)
			builtin_prepared[index].prepared = true
			batch[index] = &builtin_prepared[index]
		}
		assets.prepare_variants_batch(batch[:], rt.heap_allocator())
	})
}

builtin_module :: proc(url: string) -> (^assets.Prepared_Representation, bool) {
	for module, index in BUILTIN_MODULES {
		if module.url == url {
			prepare_builtin_modules()
			return &builtin_prepared[index], true
		}
	}
	return nil, false
}

// Matches GET and HEAD of one framework module URL.
builtin_module_response :: proc(request: ^Request) -> (Response, bool) {
	if request.method != "GET" && request.method != "HEAD" {
		return {}, false
	}
	prepared, found := builtin_module(request.path)
	if !found {
		return {}, false
	}
	return assets.prepared_representation_response(request, prepared), true
}

@(private)
builtin_response :: proc(request: ^Request, url: string) -> Response {
	prepared, _ := builtin_module(url)
	return assets.prepared_representation_response(request, prepared)
}

jsx_runtime_response :: proc(request: ^Request) -> Response {
	return builtin_response(request, JSX_RUNTIME_URL)
}

page_entry_response :: proc(request: ^Request) -> Response {
	return builtin_response(request, PAGE_ENTRY_URL)
}

data_response :: proc(request: ^Request) -> Response {
	return builtin_response(request, DATA_URL)
}

sliding_window_response :: proc(request: ^Request) -> Response {
	return builtin_response(request, SLIDING_WINDOW_URL)
}

// Server-owned memory keeps compiled modules alive through the final response.
// Nothing is written into the source tree or published until every mount succeeds.
prepare_module_mounts :: proc(
	mounts: []Module_Mount,
	development: bool,
	allocator: mem.Allocator,
	// Zero fields select the asset defaults: 16 mounts, 4096 modules, 16384
	// directory entries, 8 MiB per file and 64 MiB retained across all mounts.
	limits := assets.Asset_Limits{},
	encode := true,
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
			if !compile_module_files(&prepared[index], allocator, l, &counts, encode) {
				return nil, false
			}
		} else if !development && !compile_module_directory(&prepared[index], allocator, l, &counts, encode) {
			return nil, false
		}
	}
	if encode {
		for &cache in prepared {
			assets.add_variants(&cache.files, l, &counts, allocator)
		}
	}
	return prepared, true
}

compile_module_directory :: proc(
	cache: ^Module_Cache,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
	counts: ^assets.Asset_Counts = nil,
	encode := true,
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
	cache.files = make(map[string]assets.Prepared_Representation, allocator)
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
		is_jsx := strings.has_suffix(relative, ".jsx")
		if (!is_jsx && !strings.has_suffix(relative, ".js")) ||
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
		if is_jsx {
			url = fmt.aprintf("%s.js", relative[:len(relative) - 4], allocator = allocator)
		}

		if _, collision := cache.files[url]; collision || url in cache.left_out {
			log.errorf("JSX output collides with an existing JavaScript file: %s", url)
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
			// A JSX source that cannot be read fails only the pages that import
			// it, as one that cannot compile does.
			if is_jsx && cache.mount.isolate_failures && (read.kind == .Open_Failed || read.kind == .Read_Failed || read.kind == .Size_Changed) {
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

		if !store_module(cache, url, string(source), resolved, is_jsx, l, counts, encode, allocator) {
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
// collisions, limits, JSX compile and encodings. A name no directory walk could
// yield refuses the mount (see assets.embedded_name); hidden names are skipped.
// Plain JavaScript is served from the application's bytes, not a copy.
compile_module_files :: proc(
	cache: ^Module_Cache,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
	counts: ^assets.Asset_Counts = nil,
	encode := true,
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
	cache.files = make(map[string]assets.Prepared_Representation, allocator)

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
		is_jsx := strings.has_suffix(relative, ".jsx")
		if skip ||
		   (!is_jsx && !strings.has_suffix(relative, ".js")) ||
		   module_excluded(cache.mount.exclude, relative) {
			continue
		}

		url := relative
		if is_jsx {
			url = fmt.aprintf("%s.js", relative[:len(relative) - 4], allocator = allocator)
		}

		if _, collision := cache.files[url]; collision || url in cache.left_out {
			log.errorf("Module %s is given more than once, or JSX output collides with JavaScript", url)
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

		if !store_module(cache, url, string(file.data), relative, is_jsx, l, counts, encode, allocator) {
			return false
		}
	}

	return true
}

// Compiles one admitted source when it is JSX and keeps its representation.
// name is where a diagnostic says the source came from.
@(private)
store_module :: proc(
	cache: ^Module_Cache,
	url, source, name: string,
	is_jsx: bool,
	l: assets.Asset_Limits,
	counts: ^assets.Asset_Counts,
	encode: bool,
	allocator: mem.Allocator,
) -> bool {
	remaining := l.max_total_bytes - counts.bytes
	output := source

	if is_jsx {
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

	// Variants wait until every module is counted (assets.add_variants).
	stored := assets.prepare_representation(transmute([]u8)output, "text/javascript; charset=utf-8")
	stored.prepared = true
	cache.files[key] = stored
	counts.files += 1
	counts.bytes += len(output)
	return true
}

transform_jsx :: jsx.transform_jsx

Request :: core.Request
Response :: core.Response
make_response :: core.make_response
not_found :: core.not_found
