package saba_pages

import modules "../modules"
import assets "../assets"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import core "../core"

Page_Mount :: struct {
	directory:     string,
	shell:         string,
	module_prefix: string,
	templates:     Template_Build,
	// Bounds page preparation like an asset mount: max_files pages or template
	// variants, max_file_bytes per shell or source, max_total_bytes of prepared
	// HTML and linked modules. Zero fields select the asset defaults.
	limits:        assets.Asset_Limits,
	// Instead of directory, the page sources the application holds in memory,
	// named as for an asset mount (see assets.Asset_Mount.files). Only their
	// names matter here: each .jsx or .tsx names a route, and a module mount
	// holds its module under module_prefix.
	files:         []assets.Embedded_File,
	// Instead of the shell file, its text. Borrowed for the server's lifetime.
	shell_source:  string,
	// The layout of these pages, by its name in templates.layouts, or "" for
	// none. The layout is mounted in #app and each page in the layout.
	layout:        string,
}

// Legacy pages are present when a directory or in-memory sources name them.
legacy_pages :: proc(mount: Page_Mount) -> bool {
	return mount.directory != "" || len(mount.files) > 0
}

// Every page, legacy or compiled, is a document of the build. A legacy page's
// route names its module in `modules`; the build bundles it into the shell.
Page_Cache :: struct {
	mount:    Page_Mount,
	shell:    string,
	modules:  map[string]string,
	patterns: []string,
	build:    Build_Cache,
}

// Page routes and HTML borrow the server's arena, just like compiled modules.
prepare_pages :: proc(config: Page_Mount, development: bool, allocator: mem.Allocator, module_mounts: []modules.Module_Cache = nil) -> (Page_Cache, bool) {
	cache, prepared := prepare_legacy_pages(config, allocator)
	if !prepared { return {}, false }
	if !prepare_templates(&cache, config.templates, module_mounts, allocator, config.limits, development = development) { return {}, false }
	return cache, true
}

// The routes legacy pages name, and the shell they are served in.
prepare_legacy_pages :: proc(config: Page_Mount, allocator: mem.Allocator) -> (Page_Cache, bool) {
	if !legacy_pages(config) {
		return {}, true
	}
	if config.directory != "" && len(config.files) > 0 {
		log.error("Pages need a directory or in-memory sources, not both")
		return {}, false
	}
	if (config.shell == "") == (config.shell_source == "") {
		log.error("Pages need a shell file or shell_source, not both or neither")
		return {}, false
	}
	l, limits_valid := assets.normalize_limits(config.limits)
	if !limits_valid {
		log.error("Page limits are invalid")
		return {}, false
	}
	if !strings.has_prefix(config.module_prefix, "/") ||
	   !strings.has_suffix(config.module_prefix, "/") ||
	   !module_url_ok(fmt.tprintf("%spage.js", config.module_prefix)) {
		log.error("Pages require an absolute module prefix ending in /")
		return {}, false
	}

	root: string
	if config.directory != "" {
		error: os.Error
		root, error = root_directory(config.directory, allocator)

		if error != nil {
			log.error("Could not resolve page directory")
			return {}, false
		}

		info, stat_error := os.stat(root, allocator)

		if stat_error != nil || info.type != .Directory {
			log.error("Page directory is unavailable"); return {}, false
		}
	}

	mount := config
	mount.directory = root
	mount.shell, _ = strings.clone(config.shell, allocator)
	mount.module_prefix, _ = strings.clone(config.module_prefix, allocator)
	source := transmute([]u8)config.shell_source
	if config.shell_source != "" {
		if len(source) > l.max_file_bytes {
			log.errorf("Page shell exceeds the limit of %d bytes", l.max_file_bytes)
			return {}, false
		}
	} else {
		read: assets.Read_Error
		source, read = assets.read_limited(config.shell, l.max_file_bytes, allocator)

		if read.kind != .None {
			log.errorf("Could not read page shell (limit %d bytes): %v %v", l.max_file_bytes, read.kind, read.io)
			return {}, false
		}
	}

	if strings.count(string(source), "<!--saba:page-->") != 1 {
		log.error("Page shell must contain exactly one <!--saba:page--> placeholder")
		return {}, false
	}

	cache := Page_Cache {
		mount  = mount,
		shell   = string(source),
		modules = make(map[string]string, allocator),
	}

	routes := Page_Routes {
		sources  = make(map[string]string, allocator),
		shapes   = make(map[string]string, allocator),
		patterns = make([dynamic]string, allocator),
	}
	entry_count := 0

	if root == "" {
		seen := make(map[string]struct{}, context.temp_allocator)
		for file in config.files {
			entry_count += 1
			if entry_count > l.max_entries {
				log.errorf("Page sources exceed the limit of %d entries", l.max_entries)
				return {}, false
			}
			skip, valid := assets.embedded_name(file.name)
			if !valid {
				log.errorf("In-memory page name %q is not a path inside its mount", file.name)
				return {}, false
			}
			if skip || !page_source(file.name) {
				continue
			}
			if file.name in seen {
				log.errorf("In-memory page %q is given more than once", file.name)
				return {}, false
			}
			seen[file.name] = {}
			if !add_page_route(&cache, &routes, file.name, l, allocator) {
				return {}, false
			}
		}
	} else {
		walker := os.walker_create(root)
		defer os.walker_destroy(&walker)

		for file in os.walker_walk(&walker) {
			entry_count += 1
			if entry_count > l.max_entries {
				log.errorf("Page directory exceeds the limit of %d entries", l.max_entries)
				return {}, false
			}
			if file.type != .Regular {
				continue
			}
			relative := file.fullpath[len(root) + 1:]
			if !page_source(relative) || !module_relative_ok(relative) {
				continue
			}
			_, found, allowed := module_file(root, relative, allocator)

			if !found || !allowed {
				log.error("Page file escapes its directory")
				return {}, false
			}

			if !add_page_route(&cache, &routes, relative, l, allocator) {
				return {}, false
			}
		}

		if _, walk_error := os.walker_error(&walker); walk_error != nil {
			log.error("Could not scan page directory"); return {}, false
		}
	}
	patterns := routes.patterns
	cache.patterns = patterns[:]
	slice.sort_by(cache.patterns, literal_first)
	if len(cache.modules) * len(cache.shell) > l.max_total_bytes {
		log.errorf(
			"Prepared pages exceed the limit of %d bytes: %d pages of a %d byte shell",
			l.max_total_bytes,
			len(cache.modules),
			len(cache.shell),
		)
		return {}, false
	}
	return cache, true
}

serve_prepared_pages :: proc(request: ^Request, cache: Page_Cache, development: bool) -> (Response, bool) {
	if (request.method != .GET && request.method != .HEAD) || len(cache.build.documents) == 0 {
		return {}, false
	}
	path, decoded := document_path(request.path, request.allocator)
	if !decoded {
		return {}, false
	}
	pattern, found := matched_page(cache, request, path)
	if !found {
		return {}, false
	}
	doc, built := cache.build.documents[pattern]
	if !built {
		return {}, false
	}
	return serve_document(request, doc, development), true
}

// The built document of the compiled page at path, as serve_prepared_pages
// would choose it for request (its authorize and language hooks run with
// request's headers), uncompressed and copied into allocator. False when no
// built page matches, the page failed to build, or authorize refuses.
page_document :: proc(request: ^Request, cache: Page_Cache, path: string, allocator: mem.Allocator) -> ([]u8, bool) {
	view := request^
	view.method = .GET
	view.path = path
	view.body = nil
	decoded, readable := document_path(path, request.allocator)
	if !readable {
		return nil, false
	}
	pattern, found := matched_page(cache, &view, decoded)
	if !found {
		return nil, false
	}
	doc, built := cache.build.documents[pattern]
	if !built || doc.failed {
		return nil, false
	}
	if authorize := doc.config.authorize; authorize != nil {
		denial, allowed := authorize(doc.config.data, &view)
		if !allowed {
			core.discard_response(&denial)
			return nil, false
		}
	}
	lang := doc.config.variants[0].language
	if select_language := doc.config.language; select_language != nil {
		if selected := select_language(doc.config.data, &view); selected in doc.variants {
			lang = selected
		}
	}
	rep, has := doc.variants[lang]
	if !has || len(rep.body) == 0 {
		return nil, false
	}
	copied, failure := slice.clone(rep.body, allocator)
	return copied, failure == nil
}

page_attribute :: proc(value: string, allocator: mem.Allocator) -> string {
	result := value

	for pair in ([][2]string{{"&", "&amp;"}, {`"`, "&quot;"}, {"<", "&lt;"}, {">", "&gt;"}}) {
		result, _ = strings.replace_all(result, pair[0], pair[1], allocator)
	}

	return result
}

Request :: core.Request
Response :: core.Response

@(private)
Page_Routes :: struct {
	sources, shapes: map[string]string,
	patterns:        [dynamic]string,
	count:           int,
}

// A page is a component: JSX, or TypeScript with JSX. A .ts module has no
// markup of its own, so it can be imported but names no route.
@(private)
page_source :: proc(relative: string) -> bool {
	suffix := assets.source_suffix(relative)
	return suffix == ".jsx" || suffix == ".tsx"
}

// Adds the route one mount-relative .jsx or .tsx source names, from a directory or memory.
@(private)
add_page_route :: proc(
	cache: ^Page_Cache,
	routes: ^Page_Routes,
	relative: string,
	l: assets.Asset_Limits,
	allocator: mem.Allocator,
) -> bool {
	stem := relative[:len(relative) - len(assets.source_suffix(relative))]
	route := fmt.aprintf("/%s", stem, allocator = allocator)
	if stem == "index" {
		route = "/"
	}
	if strings.has_suffix(stem, "/index") {
		route = fmt.aprintf("/%s", stem[:len(stem) - 6], allocator = allocator)
	}
	pattern, shape, valid := page_pattern(route, allocator)
	if !valid {
		log.errorf("Invalid page route in %s", relative)
		return false
	}
	routes.count += 1
	if routes.count > l.max_files {
		log.errorf("Page directory exceeds the limit of %d pages", l.max_files)
		return false
	}
	if shape != "" {
		if previous, present := routes.shapes[shape]; present {
			log.errorf("Ambiguous parameterized routes %s and %s", previous, relative)
			return false
		}
		routes.shapes[shape] = route
		append(&routes.patterns, pattern)
		route = pattern
	}

	if previous, collision := routes.sources[route]; collision {
		// A directory index wins regardless of filesystem enumeration order.
		winner := previous
		if strings.has_suffix(stem, "/index") {
			winner = relative
		}
		log.warnf(
			"Duplicate page route %s: %s and %s; using %s (directory index takes precedence)",
			route,
			previous,
			relative,
			winner,
		)
		if winner == previous {
			return true
		}
	}

	owned_source, clone_error := strings.clone(relative, allocator)

	if clone_error != nil {
		log.error("Could not copy page source path")
		return false
	}

	routes.sources[route] = owned_source
	encoded := net.percent_encode(stem, allocator)
	encoded, _ = strings.replace_all(encoded, "%2F", "/", allocator)
	cache.modules[route] = fmt.aprintf("%s%s.js", cache.mount.module_prefix, encoded, allocator = allocator)
	return true
}

// A compiled variant's JSX: its in-memory source, or its source file read under
// the same per-file limit. name is what diagnostics call it; an in-memory
// source is called by its module URL with the .jsx extension.
@(private)
variant_source :: proc(variant: Template_Variant, limit: int, allocator: mem.Allocator) -> (source, name: string, ok: bool) {
	if (variant.source_file == "") == (variant.source == "") {
		log.errorf(
			"Template variant %s (%s) needs a source_file or a source, not both or neither",
			variant.module_url,
			variant.language,
		)
		return
	}
	if variant.source != "" {
		name = fmt.aprintf("%sx", variant.module_url, allocator = allocator)
		if len(variant.source) > limit {
			log.errorf("Cannot read %s (limit %d bytes): %v", name, limit, assets.Read_Error_Kind.Limit_Exceeded)
			return
		}
		return variant.source, name, true
	}
	bytes, read := assets.read_limited(variant.source_file, limit, allocator)
	if read.kind != .None {
		log.errorf("Cannot read %s (limit %d bytes): %v %v", variant.source_file, limit, read.kind, read.io)
		return
	}
	return string(bytes), variant.source_file, true
}
