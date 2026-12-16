package saba_pages

import jsx "../jsx"
import modules "../modules"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:path/slashpath"
import "core:reflect"
import "core:slice"
import "core:strings"
import k "shared:kessel"

// Checks each page's module graph and rewrites every import the build
// bundles to the module's key, so the bundler needs no resolution of its own.
// Failures name the module, line and column, and a page that fails leaves
// without its modules.
Module_Linker :: struct {
	input, output: map[string]string,
	allocator:     mem.Allocator,
	aliases:       map[string]string,
	externals:     []string,
	same_origin:   []string,
	import_map:    map[string]string,
	// URLs outside the build each module imports statically through the
	// import map. They load at the same time as the build modules.
	mapped:        map[string][]string,
	// The build modules each module imports, statically or dynamically. A page
	// uses every module its entry reaches through them.
	edges:         map[string][]string,
}

Import_Site :: struct {
	loc:        k.Loc,
	path:       string,
	recovery:   bool,
	is_dynamic: bool,
}

// Imported values are rewritten by their parser spans. Text containing a URL,
// including strings passed to fetch, never enters this list.
import_sites :: proc(value: any, sites: ^[dynamic]Import_Site, invalid: ^u32) -> bool {
	if value.data == nil {
		return true
	}
	switch node in value {
	case ^k.ImportDeclaration:
		append(sites, Import_Site{loc = node.source.loc, path = node.source.value})
		return true
	case ^k.ExportNamedDeclaration:
		if src, ok := node.source.(k.StringLiteral); ok {
			append(sites, Import_Site{loc = src.loc, path = src.value})
		}
	case ^k.ExportAllDeclaration:
		append(sites, Import_Site{loc = node.source.loc, path = node.source.value})
		return true
	case ^k.ImportExpression:
		if src, ok := node.source^.(^k.StringLiteral); ok {
			append(sites, Import_Site{loc = src.loc, path = src.value, is_dynamic = true})
			append(sites, Import_Site{loc = {node.loc.end, node.loc.end}, recovery = true})
			return import_sites(node.options, sites, invalid)
		}
		invalid^ = node.loc.start
		return false
	case k.Loc:
		return true
	}
	#partial switch reflect.underlying_type_kind(value.id) {
	case .Pointer:
		return import_sites(reflect.deref(value), sites, invalid)
	case .Union:
		return import_sites(reflect.get_union_variant(value), sites, invalid)
	case .Slice, .Dynamic_Array:
		for i in 0 ..< reflect.length(value) {
			if !import_sites(reflect.index(value, i), sites, invalid) {
				return false
			}
		}
	case .Struct:
		for i in 0 ..< reflect.struct_field_count(value.id) {
			field := reflect.struct_field_at(value.id, i)
			if !import_sites(reflect.struct_field_value(value, field), sites, invalid) {
				return false
			}
		}
	}
	return true
}

link_error :: proc(file, source: string, offset: u32, message: string) -> bool {
	line, column := 1, 1
	for r in source[:offset] {
		if r == '\n' {
			line += 1; column = 1
		} else {
			column += 1
		}
	}
	log.errorf("%s:%d:%d: %s", file, line, column, message)
	return false
}

js_literal :: proc(value: string, allocator: mem.Allocator) -> string {
	data, err := json.marshal(value, allocator = allocator)
	assert(err == nil)
	return string(data)
}

build_asset_url :: proc(prefix, path: string, allocator: mem.Allocator) -> string {
	encoded := net.percent_encode(path, allocator)
	fixed, _ := strings.replace_all(encoded, "%2F", "/", allocator)
	return fmt.aprintf("%s%s", prefix, fixed, allocator = allocator)
}

module_script :: proc(key: string) -> bool {
	return strings.has_suffix(key, ".js") || strings.has_suffix(key, ".mjs")
}

// Saba's own modules by name, so an application imports "saba/http" rather
// than a URL. An application alias or import map entry of the same name wins.
saba_specifier :: proc(specifier: string) -> (string, bool) {
	switch specifier {
	case "saba":
		return modules.JSX_RUNTIME_URL, true
	case "saba/http":
		return modules.HTTP_URL, true
	case "saba/data":
		return modules.DATA_URL, true
	case "saba/mutations":
		return modules.MUTATIONS_URL, true
	case "saba/editor":
		return modules.EDITOR_URL, true
	case "saba/attach":
		return modules.ATTACH_URL, true
	case "saba/sliding-window":
		return modules.SLIDING_WINDOW_URL, true
	case "saba/slot-window":
		return modules.SLOT_WINDOW_URL, true
	case "saba/scalar-records":
		return modules.SCALAR_RECORDS_URL, true
	}
	return "", false
}

// The build module a root-absolute path names: the path itself, then with
// .js, then its index.js, so imports may leave the extension off.
build_target :: proc(build: ^Module_Linker, path: string) -> (string, bool) {
	// Build graph keys outlive the parser arena that owns the specifier.
	target, valid := document_path(path, build.allocator, borrow_plain = false)
	if !valid {
		return "", false
	}
	if target in build.input {
		return target, true
	}
	for candidate in ([]string{
			strings.concatenate({target, ".js"}, build.allocator),
			strings.concatenate({target, "/index.js"}, build.allocator),
		}) {
		if candidate in build.input {
			return candidate, true
		}
	}
	return "", false
}

resolve_alias :: proc(aliases: map[string]string, specifier: string) -> string {
	if alias, ok := aliases[specifier]; ok {
		return alias
	}
	best := ""
	for key in aliases {
		if strings.has_suffix(key, "/") && strings.has_prefix(specifier, key) && len(key) > len(best) {
			best = key
		}
	}
	if best == "" {
		if own, found := saba_specifier(specifier); found {
			return own
		}
		return specifier
	}
	return strings.concatenate({aliases[best], specifier[len(best):]}, context.allocator)
}

same_origin_external :: proc(externals: []string, path: string) -> bool {
	// The build generates each page's view beside its module_url. It exists
	// only in the generation, so no external may claim it.
	if strings.has_prefix(slashpath.base(path), GENERATED_VIEW_PREFIX) {
		return false
	}
	for external in externals {
		if path == external || (strings.has_suffix(external, "/") && strings.has_prefix(path, external)) {
			return true
		}
	}
	return false
}

link_module :: proc(build: ^Module_Linker, key: string) -> bool {
	if key in build.output {
		return true
	}
	source, exists := build.input[key]
	if !exists {
		log.errorf("Missing build module %s", key)
		return false
	}
	if !module_script(key) {
		// A JSON or other non-script module has no imports to rewrite.
		build.output[key] = source
		return true
	}
	// Mark the module before visiting its imports so cyclic ESM graphs terminate.
	build.output[key] = ""
	job: k.ParseJob
	if !k.parse_job_open_inline(
		&job,
		source,
		{lang_override = .JS, source_type_override = .Module},
		key,
	) {
		log.errorf("Could not start parsing build module %s", key)
		return false
	}
	defer k.parse_job_close(&job)
	context.allocator = job.arena_alloc
	k.parse_job_run(&job)
	if len(job.parser.errors) != 0 {
		log.errorf("Could not link %s: %s", key, job.parser.errors[0].message)
		return false
	}
	sites: [dynamic]Import_Site
	invalid: u32
	if !import_sites(job.program.body, &sites, &invalid) {
		return link_error(
			key,
			source,
			invalid,
			"Expected a literal dynamic import in a compiled page",
		)
	}
	slice.sort_by(sites[:], proc(a, b: Import_Site) -> bool {return a.loc.start < b.loc.start})
	out := strings.builder_make(build.allocator)
	start := 0
	recovery := ""
	mapped_urls := make([dynamic]string, build.allocator)
	targets := make([dynamic]string, build.allocator)
	for site in sites {
		if site.recovery {
			if recovery == "" {
				recovery = jsx.jsx_helper_name(source, "__sabaUnavailable")
			}
			strings.write_string(&out, source[start:site.loc.start])
			fmt.sbprintf(&out, ".catch(%s)", recovery)
			start = int(site.loc.end)
			continue
		}
		if url, mapped := import_map_url(build.import_map, site.path); mapped {
			// Left as written: the browser resolves it through the import map,
			// so every module on the page shares one instance.
			if !site.is_dynamic {
				append(&mapped_urls, strings.clone(url, build.allocator))
			}
			continue
		}
		path := resolve_alias(build.aliases, site.path)
		allowed_external := false
		for allowed in build.externals {
			if allowed == path && strings.has_prefix(allowed, "https://") {
				allowed_external = true; break
			}
		}
		if allowed_external {
			strings.write_string(&out, source[start:site.loc.start])
			strings.write_string(&out, js_literal(path, context.allocator))
			start = int(site.loc.end)
			continue
		}
		if strings.contains_any(path, "?#\\") ||
		   strings.has_prefix(path, "//") ||
		   !(strings.has_prefix(path, "/") ||
				   strings.has_prefix(path, "./") ||
				   strings.has_prefix(path, "../")) {
			return link_error(
				key,
				source,
				site.loc.start,
				fmt.tprintf("Unsupported build import %s", path),
			)
		}
		if !strings.has_prefix(path, "/") {
			path = slashpath.join({slashpath.dir(key), path})
		}
		if same_origin_external(build.same_origin, path) {
			strings.write_string(&out, source[start:site.loc.start])
			strings.write_string(&out, js_literal(path, context.allocator))
			start = int(site.loc.end)
			continue
		}
		target, valid := build_target(build, path)
		if !valid {
			return link_error(
				key,
				source,
				site.loc.start,
				fmt.tprintf("Unresolved build import %s", path),
			)
		}
		if !link_module(build, target) {
			return false
		}
		append(&targets, target)
		strings.write_string(&out, source[start:site.loc.start])
		strings.write_string(&out, js_literal(target, context.allocator))
		start = int(site.loc.end)
	}
	strings.write_string(&out, source[start:])
	if recovery != "" {
		module :: "/__saba/template-entry.js"
		if !link_module(build, module) {
			return false
		}
		append(&targets, module)
		fmt.sbprintf(&out, "\nimport {{unavailable as %s}} from %s;\n", recovery, js_literal(module, context.allocator))
	}
	build.output[key] = strings.to_string(out)
	build.edges[key] = targets[:]
	if len(mapped_urls) > 0 {
		build.mapped[key] = mapped_urls[:]
	}
	return true
}

// The URL an import map entry gives a specifier. An exact key wins over a
// prefix ending in /, and the longest prefix wins, as in the browser.
import_map_url :: proc(imports: map[string]string, specifier: string) -> (string, bool) {
	if url, exact := imports[specifier]; exact {
		return url, true
	}
	best := ""
	for key in imports {
		if strings.has_suffix(key, "/") && strings.has_prefix(specifier, key) && len(key) > len(best) {
			best = key
		}
	}
	if best == "" {
		return "", false
	}
	return strings.concatenate({imports[best], specifier[len(best):]}, context.temp_allocator), true
}

// Resolves a page's preload entry as an import written in `base`: a build
// module comes back as its key, anything outside the build as its URL.
resolve_preload :: proc(build: ^Module_Linker, base, specifier: string) -> (module, url: string, ok: bool) {
	if mapped, found := import_map_url(build.import_map, specifier); found {
		return "", strings.clone(mapped, build.allocator), true
	}
	path := resolve_alias(build.aliases, specifier)
	for allowed in build.externals {
		if allowed == path && strings.has_prefix(allowed, "https://") {
			return "", strings.clone(path, build.allocator), true
		}
	}
	if strings.contains_any(path, "?#\\") ||
	   strings.has_prefix(path, "//") ||
	   !(strings.has_prefix(path, "/") || strings.has_prefix(path, "./") || strings.has_prefix(path, "../")) {
		return
	}
	if !strings.has_prefix(path, "/") {
		path = slashpath.join({slashpath.dir(base), path}, context.temp_allocator)
	}
	if same_origin_external(build.same_origin, path) {
		return "", strings.clone(path, build.allocator), true
	}
	target, valid := build_target(build, path)
	if !valid || !link_module(build, target) {
		return
	}
	return target, "", true
}
