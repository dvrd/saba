package saba_pages

import assets "../assets"
import core "../core"
import jsx "../jsx"
import modules "../modules"
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:path/slashpath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import rt "base:runtime"

BUILD_PATH :: "/__saba/build/"
BUILD_START :: #load("template-entry.js", string)
REPORT_URL :: "/__saba/report.js"
REPORT :: #load("report.js", string)

Template_Variant :: struct {
	language:                string,
	// Source uses the public copy for this locale. Resolve relative imports
	// against module_url as for any other application module.
	source_file, module_url: string,
	recovery_label:          string,
	// Instead of source_file, the JSX text itself, for example from #load.
	// Exactly one of the two. Development rebuilds see the same text.
	source:                  string,
	// HTML added to this variant's head, after the build's and the page's.
	head:                    string,
	// JSON embedded in this variant's document and passed to the page as
	// props.data. It is validated at build time and is the same for every
	// request that selects this variant.
	data:                    string,
}

// Where a compiled page attaches. Element serves <div id="app"> inside body;
// Body attaches to body itself, so the page's root nodes are body's children.
Page_Host :: enum {
	Element,
	Body,
}

Compiled_Page :: struct {
	// Example: /items/[id]. A literal route such as /items/new takes precedence.
	path:       string,
	variants:   []Template_Variant, // first is the default
	// Both hooks receive data, as a core handler does.
	language:   proc(data: rawptr, request: ^Request) -> string,
	authorize:  proc(data: rawptr, request: ^Request) -> (denial: Response, allowed: bool),
	data:       rawptr,
	revalidate: bool, // false means no-store, even with a matching validator
	vary:       string, // headers the application uses to select the representation
	host:       Page_Host,
	// HTML added to this page's head, after the build's head.
	head:       string,
	// Modules to preload beyond the page's static imports, such as one it
	// imports dynamically or one an external module loads. Each is resolved as
	// an import written in the variant's module_url; a build module brings its
	// own static imports with it. One that does not resolve fails the build.
	preload:    []string,
}

// The recovery link is in the document before any script runs, so it still
// works when the entry never loads. It stays invisible for four seconds
// unless startup fails first; a page that starts in time never shows it.
// The rule is a build file, not an inline <style>, so a Content-Security-Policy
// of style-src 'self' allows it. Like the build's modules it is immutable under
// the generation's URL, and the page links it from the head so it applies
// before the link is first painted.
RECOVERY_STYLESHEET_PATH :: "/__saba/recover.css"
RECOVERY_STYLESHEET :: `@keyframes saba-recover{from{visibility:hidden}to{visibility:visible}}[data-saba-recover]{animation:saba-recover 0s 4s both}`

// Saba writes these itself; an application head may not.
HEAD_REFUSED :: [?]string{"<title", "<base", "<meta charset", "<html", "</head", "<body"}
HEAD_MAX_BYTES :: 64 * 1024

Template_Build :: struct {
	pages:               []Compiled_Page,
	// HTML added to the head of every compiled page: stylesheets, favicons,
	// color-scheme, font preloads, a script that must run before first paint.
	// It is trusted markup and is not escaped. Each page and variant may add
	// more; the order is build, page, variant, then Saba's module preloads.
	head:                string,
	// Add this directory to retained deployment storage to serve old builds
	// across process restarts. Removing a retired archive takes effect on reload.
	archive_directory:   string,
	archive_retention:   Archive_Retention,
	// A specifier matching a key is replaced by its value. A key ending in /
	// replaces that prefix, so "@app/" -> "/web/" maps "@app/x.js" to
	// "/web/x.js". An exact key wins over a prefix; the longest prefix wins.
	aliases:             map[string]string,
	// https:// modules that never change. They load from their own URL.
	immutable_externals: []string,
	// Same-origin modules the application serves itself, such as the modules
	// its other pages already load. An entry is a root-absolute path, or a
	// prefix ending in /. An import that resolves to one stays as written, so
	// the page shares one module instance with the rest of the application.
	// They are not bundled, preloaded or versioned with the generation.
	externals:           []string,
	// An import map Saba writes into every compiled page before any other
	// script, for modules that carry their own version, such as
	// "mesa" -> "/vendor/mesa.js?v=3". A key is a bare specifier; one ending in
	// / maps a prefix, and its value must end in / too. A value is a
	// root-absolute path outside /__saba/, which may have a query, or an
	// https:// URL. An import matching a key stays as written, so every module
	// on the page shares the mapped instance, and a static one is preloaded.
	// The map is an inline script: put import_map_source(build) in script-src.
	// A head may not hold an import map of its own.
	import_map:          map[string]string,
	// A page whose source cannot be read, compiled or linked answers 503 and
	// is logged, and every other route still serves. Without it the build
	// fails. A configuration error (path, language, label, module URL,
	// limits) fails the build either way.
	isolate_page_failures: bool,
	// Serve each bundle file's source map beside it, named by a
	// sourceMappingURL. Development builds always do. The map leads back to the
	// JSX and embeds it, so turn this on in a release only where the source may
	// be public. Without it a release keeps its maps on the server
	// (Build_Cache.source_maps) and serves none.
	source_maps:         bool,
	// Compiled pages send uncaught errors and unhandled rejections to
	// POST /__saba/errors, where the server reads each stack back to the
	// sources through the kept maps and logs it, or hands it to on_report.
	client_errors:       Client_Error_Reports,
}

// How long superseded generations stay in archive_directory. Each build applies
// this when it prepares: it drops what has expired, then loads what is left.
Archive_Retention :: struct {
	// Counted from the first build that found the generation superseded, not
	// from when it was built. Zero selects 7 days; negative sets no age limit.
	max_age:           time.Duration,
	// Superseded generations kept besides the active one, newest first.
	// Zero selects 8; negative sets no count limit.
	max_count:         int,
	// Largest archive file a build will read. Zero selects the 64 MiB maximum.
	max_archive_bytes: int,
	// A request for a generation this process does not hold looks for it in
	// archive_directory, so processes that share the directory serve each
	// other's builds. Each generation is looked for at most once per interval.
	// Zero selects 2 seconds; negative never looks after preparation.
	rescan_interval:   time.Duration,
}

Compiled_Document :: struct {
	config:   Compiled_Page,
	// The page's source could not be read, compiled or linked; it answers 503.
	failed:   bool,
	variants: map[string]assets.Prepared_Representation,
}

Build_Cache :: struct {
	id:        string,
	documents: map[string]Compiled_Document,
	files:     map[string]assets.Prepared_Representation,
	// Each bundle file's source map, composed back to the JSX, by the file's
	// URL. Kept whether or not the maps are served.
	source_maps: map[string]string,
	// From Template_Build.client_errors.
	client_errors: Client_Error_Reports,
	// Nil without an archive directory. Release with release_build.
	late:      ^Late_Generations,
}

DEFAULT_ARCHIVE_RESCAN_INTERVAL :: 2 * time.Second
// Distinct generations looked for within one interval, whatever their names.
LATE_ATTEMPTS :: 32
// Generations loaded after preparation, when retention sets no count limit.
LATE_GENERATIONS_MAX :: 64

// Generations that other processes wrote to the shared archive after this one
// prepared. Lookups, loads and storage are serialized by mu; loaded files live in
// arena until release_build, so a response may borrow them like prepared files.
Late_Generations :: struct {
	mu:        sync.Mutex,
	directory: string,
	interval:  time.Duration,
	max_age:   time.Duration,
	max_bytes: int,
	max_count: int,
	// Generations this process holds: prepared, retained or loaded late.
	held:      map[string]bool,
	loaded:    int,
	arena:     mem.Dynamic_Arena,
	files:     map[string]assets.Prepared_Representation,
	identity_pending: map[string]bool,
	attempts:  [LATE_ATTEMPTS]Late_Attempt,
}

@(private)
Late_Attempt :: struct {
	id:     [64]u8,
	length: int,
	at:     time.Tick,
}

// Frees what was loaded after preparation. Call once no request can reach the
// build; the rest of the cache belongs to the allocator that prepared it.
release_build :: proc(build: ^Build_Cache) {
	if build == nil || build.late == nil {
		return
	}
	mem.dynamic_arena_destroy(&build.late.arena)
	build.late.files = nil
	build.late.held = nil
	build.late = nil
}

// Generations are named by content: the digest covers every linked module and
// document, so processes built from the same sources advertise the same URLs
// and a restart keeps browser caches. Different bytes never share an identity.
BUILD_ID_BYTES :: 16

@(private)
Pending_Document :: struct {
	pattern, language: string,
	// The document is finished once the bundle names the files to preload:
	// head, the preload links, body, the entry's script, then tail.
	head, body, tail, html: string,
	// Written into the entry's script element after its src.
	script_attributes:      string,
	start:                  string, // the page's entry module
	extra:                  []string, // build modules from Compiled_Page.preload
	urls:                   []string, // preloads outside the build
}

@(private)
hash_length :: proc(hasher: ^sha2.Context_256, value: int) {
	bytes: [8]u8
	endian.put_u64(bytes[:], .Little, u64(value))
	sha2.update(hasher, bytes[:])
}

@(private)
hash_text :: proc(hasher: ^sha2.Context_256, text: string) {
	hash_length(hasher, len(text))
	sha2.update(hasher, transmute([]u8)text)
}

// Text that refers to its own generation hashes as the pieces around each
// reference, so the identity does not depend on the placeholder that stood there.
@(private)
hash_generation_text :: proc(hasher: ^sha2.Context_256, text, placeholder: string) {
	hash_length(hasher, strings.count(text, placeholder) + 1)
	rest := text
	for {
		at := strings.index(rest, placeholder)
		if at < 0 {
			hash_text(hasher, rest)
			return
		}
		hash_text(hasher, rest[:at])
		rest = rest[at + len(placeholder):]
	}
}

@(private)
hex_string :: proc(bytes: []u8, allocator: mem.Allocator) -> string {
	alphabet := "0123456789abcdef"
	out := make([]u8, len(bytes) * 2, allocator)
	for value, index in bytes {
		out[index * 2] = alphabet[value >> 4]
		out[index * 2 + 1] = alphabet[value & 15]
	}
	return string(out)
}

prepare_templates :: proc(
	cache: ^Page_Cache,
	config: Template_Build,
	mounts: []modules.Module_Cache,
	allocator: mem.Allocator,
	limits := assets.Asset_Limits{},
	development := false,
) -> bool {
	if len(config.pages) == 0 && len(cache.modules) == 0 {
		return true
	}
	l, limits_valid := assets.normalize_limits(limits)
	if !limits_valid {
		log.error("Page limits are invalid")
		return false
	}
	for external in config.externals {
		if !strings.has_prefix(external, "/") ||
		   strings.has_prefix(external, "//") ||
		   strings.has_prefix(external, "/__saba/") ||
		   strings.contains_any(external, "?#\\ ") {
			log.errorf("Same-origin external %q must be a root-absolute path outside /__saba/", external)
			return false
		}
	}
	for key, url in config.import_map {
		if reason := import_map_entry_problem(key, url); reason != "" {
			log.errorf("Import map entry %q -> %q: %s", key, url, reason)
			return false
		}
	}
	context.allocator = allocator
	// Unpredictable, so no source text can already contain it.
	nonce: [16]u8
	crypto.rand_bytes(nonce[:])
	placeholder := fmt.aprintf("pending-%s", hex_string(nonce[:], allocator))
	prefix := fmt.aprintf("%s%s", BUILD_PATH, placeholder)
	linker := Module_Linker {
		input     = make(map[string]string),
		output    = make(map[string]string),
		allocator = allocator,
		aliases   = config.aliases,
		externals = config.immutable_externals,
		same_origin = config.externals,
		import_map = config.import_map,
		mapped    = make(map[string][]string),
	}
	import_map_tag := ""
	if len(config.import_map) > 0 {
		import_map_tag = fmt.aprintf(`<script type="importmap">%s</script>`, import_map_json(config.import_map, allocator))
	}
	// Maps of each module's compilation from JSX, by key. A mount module's is
	// made only if the module reaches the bundle.
	input_maps := make(map[string]Decoded_Map)
	origins := make(map[string]Mount_Origin)
	for mount, index in mounts {
		for key, code in mount.files {
			url := fmt.aprintf("%s%s", mount.mount.prefix, key)
			if url not_in linker.input {
				linker.input[url] = code
				origins[url] = {index, key}
			}
		}
	}
	linker.input[modules.JSX_RUNTIME_URL] = modules.JSX_RUNTIME
	linker.input[modules.SLIDING_WINDOW_URL] = modules.SLIDING_WINDOW
	linker.input[modules.SLOT_WINDOW_URL] = modules.SLOT_WINDOW
	linker.input[modules.SCALAR_RECORDS_URL] = modules.SCALAR_RECORDS
	linker.input[modules.HTTP_URL] = modules.HTTP
	linker.input[modules.DATA_URL] = modules.DATA
	linker.input[modules.MUTATIONS_URL] = modules.MUTATIONS
	linker.input[modules.EDITOR_URL] = modules.EDITOR
	linker.input[modules.ATTACH_URL] = modules.ATTACH
	linker.input[modules.PAGE_ENTRY_URL] = modules.PAGE_ENTRY
	linker.input["/__saba/template-entry.js"] = BUILD_START
	linker.input[REPORT_URL] = REPORT
	recovery_stylesheet := fmt.aprintf(
		`<link rel="stylesheet" href="%s">`,
		page_attribute(build_asset_url(prefix, RECOVERY_STYLESHEET_PATH, allocator), allocator),
	)

	configs := make(map[string]Compiled_Page)
	failed_pages := make(map[string]bool)
	pending := make([dynamic]Pending_Document)
	patterns := make([dynamic]string)
	append(&patterns, ..cache.patterns)
	seen := make(map[string]string)
	for pattern in cache.patterns {
		parts := strings.split(pattern, "/")
		for &part in parts {
			if strings.has_prefix(part, ":") {
				part = ":"
			}
		}
		seen[strings.join(parts, "/")] = pattern
	}
	variant_count := 0
	for page, n in config.pages {
		if len(page.path) == 0 ||
		   page.path[0] != '/' ||
		   (page.path != "/" &&
				   (!module_relative_ok(page.path[1:]) ||
						   strings.has_suffix(page.path, "/") ||
						   strings.contains_any(page.path, "?#%"))) {
			log.errorf("Invalid compiled page path %q: expected /segment or /[name] segments without a trailing slash", page.path)
			return false
		}
		if len(page.variants) == 0 {
			log.errorf("Compiled page %s declares no template variant", page.path)
			return false
		}
		pattern, shape, valid := page_pattern(page.path, allocator)
		if !valid {
			log.errorf("Invalid route parameters in compiled page %s", page.path)
			return false
		}
		if pattern in configs {
			log.errorf("Compiled page %s is declared more than once", page.path)
			return false
		}
		if shape != "" {
			old, exists := seen[shape]
			if exists && old != pattern {
				log.errorf("Ambiguous parameterized routes %s and %s", old, pattern)
				return false
			}
			if !exists {
				append(&patterns, pattern)
			}
			seen[shape] = pattern
		}
		if page.revalidate && page.language != nil && page.vary == "" {
			log.errorf("Compiled page %s: negotiated document revalidation requires Vary", page.path)
			return false
		}
		languages := make(map[string]bool)
		failed := false
		pending_before := len(pending)
		linked_before: Linker_Keys
		if config.isolate_page_failures {
			linked_before = linker_keys(&linker)
		}
		// A content failure ends this page. With isolation it is logged and the
		// page's own linker entries are dropped, so the generation never holds
		// half a page; the remaining variants are still checked for configuration.
		content_failed :: proc(isolate: bool, failed: ^bool) -> bool {
			failed^ = true
			return isolate
		}
		for variant, v in page.variants {
			if variant.language == "" {
				log.errorf("Compiled page %s: variant %d has no language", page.path, v)
				return false
			}
			if variant.language in languages {
				log.errorf("Compiled page %s declares language %s more than once", page.path, variant.language)
				return false
			}
			if variant.recovery_label == "" {
				log.errorf("Compiled page %s (%s) has no recovery label", page.path, variant.language)
				return false
			}
			if !module_url_ok(variant.module_url) {
				log.errorf(
					"Compiled page %s (%s): module URL %q must be a root-absolute .js path",
					page.path,
					variant.language,
					variant.module_url,
				)
				return false
			}
			variant_count += 1
			if variant_count > l.max_files {
				log.errorf("Compiled page variants exceed the limit of %d", l.max_files)
				return false
			}
			languages[variant.language] = true
			head := strings.concatenate({config.head, page.head, variant.head})
			if len(config.import_map) > 0 && strings.contains(strings.to_lower(head, context.temp_allocator), "importmap") {
				log.errorf("Compiled page %s (%s): the head holds an import map; use Template_Build.import_map", page.path, variant.language)
				return false
			}
			if !head_ok(head) {
				log.errorf(
					"Compiled page %s (%s): head must stay under %d bytes and leave title, base, charset, html, head and body to Saba",
					page.path,
					variant.language,
					HEAD_MAX_BYTES,
				)
				return false
			}
			data_script := ""
			if variant.data != "" {
				if !json.is_valid(transmute([]u8)variant.data, .JSON) {
					log.errorf("Compiled page %s (%s): data is not valid JSON", page.path, variant.language)
					return false
				}
				// Valid JSON has < only inside strings, where \u003c means the same.
				safe, _ := strings.replace_all(variant.data, "<", `\u003c`)
				data_script = fmt.aprintf(`<script type="application/json" data-saba-data>%s</script>`, safe)
			}
			if (variant.source_file == "") == (variant.source == "") {
				log.errorf(
					"Template variant %s (%s) needs a source_file or a source, not both or neither",
					variant.module_url,
					variant.language,
				)
				return false
			}
			if failed {
				continue
			}
			source, name, read := variant_source(variant, l.max_file_bytes, allocator)
			if !read {
				if config.isolate_page_failures {
					log.errorf("Compiled page %s (%s)%s", page.path, variant.language, ISOLATED_SUFFIX)
				}
				if content_failed(config.isolate_page_failures, &failed) {continue}
				return false
			}
			view_map: jsx.Source_Map
			template, diagnostic := jsx.compile_page_template(source, name, allocator, &view_map)
			if diagnostic.message != "" || !template.supported {
				log.errorf(
					"Cannot compile template %s: %s%s",
					name,
					diagnostic.message if diagnostic.message != "" else template.reason,
					ISOLATED_SUFFIX if config.isolate_page_failures else "",
				)
				if content_failed(config.isolate_page_failures, &failed) {continue}
				return false
			}
			// A virtual sibling preserves the resolution base for relative imports.
			view := slashpath.join(
				{slashpath.dir(variant.module_url), fmt.aprintf("%s%d-%d.js", GENERATED_VIEW_PREFIX, n, v)},
			)
			start := fmt.aprintf("/__saba/entry-%d-%d.js", n, v)
			if view in linker.input || start in linker.input {
				log.errorf("Generated module %s or %s collides with an application module", view, start)
				return false
			}
			linker.input[view] = template.javascript
			if document, ok := modules.source_map_document(view_map, source, view, name, allocator); ok {
				if decoded, decoded_ok := decode_source_map(document, allocator); decoded_ok {
					input_maps[view] = decoded
				}
			}
			linker.input[start] = fmt.aprintf(
				"import {{startPage}} from '/__saba/template-entry.js';\nimport {{__sabaAttach}} from %s;\nstartPage(%s,%s,%s,__sabaAttach);",
				js_literal(view, allocator),
				js_literal(placeholder, allocator),
				js_literal(pattern, allocator),
				js_literal(variant.language, allocator),
			)
			if !link_module(&linker, start) {
				log.errorf(
					"Could not link compiled page %s (%s)%s",
					page.path,
					variant.language,
					ISOLATED_SUFFIX if config.isolate_page_failures else "",
				)
				if content_failed(config.isolate_page_failures, &failed) {continue}
				return false
			}
			extra := make([dynamic]string)
			urls := make([dynamic]string)
			preloads_resolved := true
			for specifier in page.preload {
				module, url, resolved := resolve_preload(&linker, variant.module_url, specifier)
				if !resolved {
					log.errorf(
						"Compiled page %s (%s): cannot preload %q%s",
						page.path,
						variant.language,
						specifier,
						ISOLATED_SUFFIX if config.isolate_page_failures else "",
					)
					preloads_resolved = false
					break
				}
				if module != "" {
					append(&extra, module)
				} else {
					append(&urls, url)
				}
			}
			if !preloads_resolved {
				if content_failed(config.isolate_page_failures, &failed) {continue}
				return false
			}
			host_open, host_close := `<body><div id="app" data-saba-host `, `</div>`
			if page.host == .Body {
				// The recovery link is inside body, so body is never announced as busy.
				host_open, host_close = `<body data-saba-host `, ``
			}
			append(
				&pending,
				Pending_Document {
					pattern = pattern,
					language = variant.language,
					head = fmt.aprintf(
						`<!doctype html><html lang="%s"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>%s</title>%s%s%s`,
						page_attribute(variant.language, allocator),
						page_attribute(template.title, allocator),
						import_map_tag,
						head,
						recovery_stylesheet,
					),
					body = fmt.aprintf(
						`</head>%sdata-saba-pending%s data-generation="%s" data-route="%s"%s>%s%s<a data-saba-recover href="">%s</a>%s`,
						host_open,
						"" if page.host == .Body else ` aria-busy="true"`,
						placeholder,
						page_attribute(pattern, allocator),
						"" if config.client_errors.disabled else " data-saba-report",
						template.html,
						host_close,
						page_attribute(variant.recovery_label, allocator),
						data_script,
					),
					tail = "</body></html>",
					start = start,
					extra = extra[:],
					urls = urls[:],
				},
			)
		}
		if failed {
			resize(&pending, pending_before)
			drop_new_linker_keys(&linker, linked_before)
			failed_pages[pattern] = true
		}
		configs[pattern] = page
	}
	if !add_legacy_pages(cache, &linker, &pending, &configs, &failed_pages, placeholder, config, allocator) {
		return false
	}

	// Every page that linked is bundled at once. A failed page's modules have
	// already left the linker, so nothing of it reaches the bundle.
	served := make(map[string]string)
	served[RECOVERY_STYLESHEET_PATH] = RECOVERY_STYLESHEET
	kept_maps := make(map[string]string)
	if len(pending) > 0 {
		entries := make([dynamic]string)
		for document in pending {
			append(&entries, document.start)
		}
		bundle, bundled := bundle_pages(linker.output, entries[:], minify = !development, allocator = allocator)
		if !bundled {
			return false
		}
		serve_maps := config.source_maps || development
		by_key := make(map[string]^Bundled_File)
		entry_file := make(map[string]string)
		module_file := make(map[string]string)
		for &file in bundle {
			by_key[file.key] = &file
			if file.entry != "" {
				entry_file[file.entry] = file.key
			}
			for module in file.modules {
				module_file[module] = file.key
				if module in input_maps {
					continue
				}
				if origin, found := origins[module]; found {
					if decoded, made := mount_input_map(mounts[origin.mount], origin.key, module, l.max_file_bytes, allocator); made {
						input_maps[module] = decoded
					}
				}
			}
		}
		for file in bundle {
			served[file.key] = file.code
			if file.map_json == "" {
				continue
			}
			name := slashpath.base(file.key)
			composed, composed_ok := compose_source_maps(file.map_json, name, input_maps, allocator)
			if !composed_ok {
				log.errorf("Cannot compose the source map of %s", file.key)
				return false
			}
			kept_maps[file.key] = composed
			if serve_maps {
				map_key := fmt.aprintf("%s%s", file.key, modules.SOURCE_MAP_SUFFIX)
				served[file.key] = fmt.aprintf(
					"%s\n//# sourceMappingURL=%s\n",
					file.code,
					net.percent_encode(slashpath.base(map_key), allocator),
				)
				served[map_key] = composed
			}
		}
		for &document in pending {
			entry := entry_file[document.start]
			document.html = fmt.aprintf(
				`%s%s%s<script type="module" src="%s"%s></script>%s`,
				document.head,
				page_preloads(by_key, module_file, linker.mapped, prefix, entry, document.extra, document.urls),
				document.body,
				page_attribute(build_asset_url(prefix, entry, allocator), allocator),
				document.script_attributes,
				document.tail,
			)
		}
	}

	// Name the generation after everything it will serve, in a stable order.
	keys := make([dynamic]string)
	for key in served {
		append(&keys, key)
	}
	slice.sort(keys[:])
	slice.sort_by(pending[:], proc(a, b: Pending_Document) -> bool {
		return a.pattern < b.pattern || (a.pattern == b.pattern && a.language < b.language)
	})
	hasher: sha2.Context_256
	sha2.init_256(&hasher)
	total := 0
	hash_length(&hasher, len(keys))
	for key in keys {
		hash_text(&hasher, key)
		hash_generation_text(&hasher, served[key], placeholder)
		total += len(served[key])
	}
	failed_patterns := make([dynamic]string)
	for pattern in failed_pages {
		append(&failed_patterns, pattern)
	}
	slice.sort(failed_patterns[:])
	hash_length(&hasher, len(failed_patterns))
	for pattern in failed_patterns {
		hash_text(&hasher, pattern)
	}
	hash_length(&hasher, len(pending))
	for document in pending {
		hash_text(&hasher, document.pattern)
		hash_text(&hasher, document.language)
		hash_generation_text(&hasher, document.html, placeholder)
		total += len(document.html)
	}
	if total > l.max_total_bytes {
		log.errorf("Compiled pages exceed the limit of %d bytes: %d", l.max_total_bytes, total)
		return false
	}
	digest: [sha2.DIGEST_SIZE_256]u8
	sha2.final(&hasher, digest[:])
	id := hex_string(digest[:BUILD_ID_BYTES], allocator)

	build := Build_Cache {
		id          = id,
		documents   = make(map[string]Compiled_Document),
		files       = make(map[string]assets.Prepared_Representation),
		source_maps = make(map[string]string),
		client_errors = config.client_errors,
	}
	for key, document in kept_maps {
		build.source_maps[fmt.aprintf("%s%s%s", BUILD_PATH, id, key)] = document
	}
	for pattern, page in configs {
		build.documents[pattern] = {
			config   = page,
			failed   = failed_pages[pattern],
			variants = make(map[string]assets.Prepared_Representation),
		}
	}
	// Identity first; the encodings of the whole generation then share threads.
	for document in pending {
		html, _ := strings.replace_all(document.html, placeholder, id)
		doc := &build.documents[document.pattern]
		doc.variants[document.language] = assets.prepare_representation(
			transmute([]u8)html,
			"text/html; charset=utf-8",
		)
	}
	linked := make(map[string]string)
	for key in keys {
		source, _ := strings.replace_all(served[key], placeholder, id)
		linked[key] = source
		build.files[fmt.aprintf("%s%s%s", BUILD_PATH, id, key)] = assets.prepare_representation(
			transmute([]u8)source,
			build_content_type(key),
		)
	}
	{
		// Neither map gains a key until the batch is done.
		encode := make([dynamic]^assets.Prepared_Representation, 0, len(build.files) + len(pending), context.temp_allocator)
		for _, &doc in build.documents {
			for _, &variant in doc.variants {
				append(&encode, &variant)
			}
		}
		for _, &file in build.files {
			append(&encode, &file)
		}
		for prepared in encode {
			prepared.prepared = true
		}
		assets.prepare_variants_batch(
			encode[:],
			allocator,
			level = core.BROTLI_DYNAMIC_LEVEL if development else core.BROTLI_PREPARED_LEVEL,
		)
	}
	if config.archive_directory != "" {
		if !archive_build(&build, linked, config.archive_directory, config.archive_retention, allocator) {
			return false
		}
		if config.archive_retention.rescan_interval >= 0 {
			build.late = late_generations(build, config.archive_directory, config.archive_retention, allocator)
		}
	}
	cache.patterns = patterns[:]
	slice.sort_by(cache.patterns, literal_first)
	cache.build = build
	return true
}

LEGACY_LANGUAGE :: ""

// Each legacy route's module becomes an entry of the build, started by the
// framework's page entry, and its document is the shell: preloads close the
// head, and the entry's script stands where the shell has <!--saba:page-->.
// A page that cannot link fails the build, or with isolate_page_failures
// answers 503.
@(private)
add_legacy_pages :: proc(
	cache: ^Page_Cache,
	linker: ^Module_Linker,
	pending: ^[dynamic]Pending_Document,
	configs: ^map[string]Compiled_Page,
	failed_pages: ^map[string]bool,
	placeholder: string,
	config: Template_Build,
	allocator: mem.Allocator,
) -> bool {
	routes := make([dynamic]string, 0, len(cache.modules), allocator)
	for route in cache.modules {
		append(&routes, route)
	}
	slice.sort(routes[:])
	marker := "<!--saba:page-->"
	at := strings.index(cache.shell, marker)
	head_end := strings.index(strings.to_lower(cache.shell, context.temp_allocator), "</head>")
	if head_end < 0 || head_end > at {
		head_end = at
	}
	for route, n in routes {
		if route in configs {
			log.errorf("Page %s is both a legacy page and a compiled page", route)
			return false
		}
		module := cache.modules[route]
		start := fmt.aprintf("/__saba/legacy-%d.js", n)
		before := linker_keys(linker) if config.isolate_page_failures else {}
		linker.input[start] = fmt.aprintf(
			"import {{startLegacyPage}} from %s;\nimport * as page from %s;\nstartLegacyPage(page);",
			js_literal(modules.PAGE_ENTRY_URL, allocator),
			js_literal(module, allocator),
		)
		variants := make([]Template_Variant, 1, allocator)
		variants[0] = {language = LEGACY_LANGUAGE}
		configs[route] = {path = route, variants = variants, revalidate = true}
		if !link_module(linker, start) {
			log.errorf("Could not link page %s (%s)%s", route, module, ISOLATED_SUFFIX if config.isolate_page_failures else "")
			if !config.isolate_page_failures {
				return false
			}
			drop_new_linker_keys(linker, before)
			failed_pages[route] = true
			continue
		}
		append(
			pending,
			Pending_Document {
				pattern = route,
				language = LEGACY_LANGUAGE,
				head = cache.shell[:head_end],
				body = cache.shell[head_end:at],
				tail = cache.shell[at + len(marker):],
				script_attributes = fmt.aprintf(
					` data-saba-page data-generation="%s" data-route="%s"%s`,
					placeholder,
					page_attribute(route, allocator),
					"" if config.client_errors.disabled else " data-saba-report",
				),
				start = start,
			},
		)
	}
	return true
}

// A linked file keeps the type its extension names; modules are JavaScript.
ISOLATED_SUFFIX :: "; the route answers 503"
GENERATED_VIEW_PREFIX :: ".saba-view-"

@(private)
Mount_Origin :: struct {
	mount: int,
	key:   string,
}

// The map of a mount module's compilation from JSX. The JSX is read again
// from the mount; a module written as JavaScript has none.
mount_input_map :: proc(
	mount: modules.Module_Cache,
	key, url: string,
	max_bytes: int,
	allocator: mem.Allocator,
) -> (
	Decoded_Map,
	bool,
) {
	if !strings.has_suffix(key, ".js") {
		return {}, false
	}
	relative := fmt.tprintf("%s.jsx", key[:len(key) - len(".js")])
	path := relative
	source: []u8
	if len(mount.mount.files) > 0 {
		found := false
		for file in mount.mount.files {
			if file.name == relative {
				source, found = file.data, true
				break
			}
		}
		if !found {
			return {}, false
		}
	} else {
		path = fmt.tprintf("%s/%s", mount.mount.directory, relative)
		read: assets.Read_Error
		source, read = assets.read_limited(path, max_bytes, allocator)
		if read.kind != .None {
			return {}, false
		}
	}
	compiled: jsx.Source_Map
	if _, error := jsx.transform_jsx(string(source), path, allocator, &compiled); error.message != "" {
		return {}, false
	}
	document, ok := modules.source_map_document(compiled, string(source), url, relative, allocator)
	if !ok {
		return {}, false
	}
	return decode_source_map(document, allocator)
}

// Module preloads for a page: the files its entry imports statically, then
// each preloaded build module's file and its imports, then every URL the
// page's modules import through the import map, and each URL in `urls`.
page_preloads :: proc(
	files: map[string]^Bundled_File,
	module_file: map[string]string,
	mapped: map[string][]string,
	prefix, entry: string,
	extra, urls: []string,
) -> string {
	visited := make(map[string]bool, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	tags := strings.builder_make()
	linked := make(map[string]bool, context.temp_allocator)
	link :: proc(tags: ^strings.Builder, linked: ^map[string]bool, url: string) {
		if url in linked {
			return
		}
		linked[url] = true
		fmt.sbprintf(tags, `<link rel="modulepreload" href="%s">`, page_attribute(url, context.temp_allocator))
	}
	visit :: proc(files: map[string]^Bundled_File, visited: ^map[string]bool, order: ^[dynamic]string, key: string) {
		if key in visited^ {
			return
		}
		visited[key] = true
		append(order, key)
		if file, found := files[key]; found {
			for imported in file.imports {
				visit(files, visited, order, imported)
			}
		}
	}
	visit(files, &visited, &order, entry)
	for module in extra {
		if key, found := module_file[module]; found {
			visit(files, &visited, &order, key)
		}
	}
	for key in order[1:] {
		link(&tags, &linked, build_asset_url(prefix, key, context.temp_allocator))
	}
	for key in order {
		if file, found := files[key]; found {
			for module in file.modules {
				for url in mapped[module] {
					link(&tags, &linked, url)
				}
			}
		}
	}
	for url in urls {
		link(&tags, &linked, url)
	}
	return strings.to_string(tags)
}

Linker_Keys :: struct {
	input, output: map[string]bool,
}

linker_keys :: proc(linker: ^Module_Linker) -> Linker_Keys {
	keys := Linker_Keys {
		input  = make(map[string]bool, context.temp_allocator),
		output = make(map[string]bool, context.temp_allocator),
	}
	for key in linker.input {
		keys.input[key] = true
	}
	for key in linker.output {
		keys.output[key] = true
	}
	return keys
}

// Modules first reached by a failed page leave with it. A module an earlier
// page linked stays, already complete.
drop_new_linker_keys :: proc(linker: ^Module_Linker, before: Linker_Keys) {
	drop := make([dynamic]string, context.temp_allocator)
	for key in linker.output {
		if key not_in before.output {
			append(&drop, key)
		}
	}
	for key in drop {
		delete_key(&linker.output, key)
		delete_key(&linker.mapped, key)
	}
	clear(&drop)
	for key in linker.input {
		if key not_in before.input {
			append(&drop, key)
		}
	}
	for key in drop {
		delete_key(&linker.input, key)
	}
}

// The import map's JSON, keys sorted so the bytes and their hash are stable.
import_map_json :: proc(imports: map[string]string, allocator: mem.Allocator) -> string {
	keys := make([dynamic]string, 0, len(imports), context.temp_allocator)
	for key in imports {
		append(&keys, key)
	}
	slice.sort(keys[:])
	out := strings.builder_make(allocator)
	strings.write_string(&out, `{"imports":{`)
	for key, index in keys {
		if index > 0 {
			strings.write_byte(&out, ',')
		}
		// JSON may escape <, so the script cannot close early.
		name, _ := strings.replace_all(js_literal(key, context.temp_allocator), "<", `\u003c`, context.temp_allocator)
		url, _ := strings.replace_all(js_literal(imports[key], context.temp_allocator), "<", `\u003c`, context.temp_allocator)
		fmt.sbprintf(&out, "%s:%s", name, url)
	}
	strings.write_string(&out, "}}")
	return strings.to_string(out)
}

// The Content-Security-Policy source that allows the import map Saba writes
// for this build, such as 'sha256-...', for script-src. Empty without one.
// It depends only on import_map, so it can be computed before preparing.
import_map_source :: proc(build: Template_Build, allocator := context.allocator) -> string {
	if len(build.import_map) == 0 {
		return ""
	}
	text := import_map_json(build.import_map, context.temp_allocator)
	digest: [sha2.DIGEST_SIZE_256]u8
	hasher: sha2.Context_256
	sha2.init_256(&hasher)
	sha2.update(&hasher, transmute([]u8)text)
	sha2.final(&hasher, digest[:])
	encoded, _ := base64.encode(digest[:], allocator = context.temp_allocator)
	return fmt.aprintf("'sha256-%s'", encoded, allocator = allocator)
}

@(private)
import_map_entry_problem :: proc(key, url: string) -> string {
	switch {
	case key == "" || strings.contains_any(key, " \t\n\r\\"):
		return "a key is a bare specifier without spaces"
	case strings.has_prefix(key, "/") || strings.has_prefix(key, "./") || strings.has_prefix(key, "../") || strings.contains(key, ":"):
		return "a key is a bare specifier, not a path or URL; the build resolves those itself"
	case strings.has_suffix(key, "/") != strings.has_suffix(url, "/"):
		return "a prefix key and its value both end in /"
	case strings.contains_any(url, " \t\n\r\\#"):
		return "a value has no spaces, backslashes or fragment"
	case strings.has_prefix(url, "https://") && len(url) > len("https://"):
		return ""
	case !strings.has_prefix(url, "/") || strings.has_prefix(url, "//") || strings.has_prefix(url, "/__saba/"):
		return "a value is a root-absolute path outside /__saba/ or an https:// URL"
	case strings.has_suffix(key, "/") && strings.contains(url, "?"):
		return "a prefix value has no query"
	}
	return ""
}

head_ok :: proc(head: string) -> bool {
	if len(head) > HEAD_MAX_BYTES {
		return false
	}
	lower := strings.to_lower(head, context.temp_allocator)
	for refused in HEAD_REFUSED {
		if strings.contains(lower, refused) {
			return false
		}
	}
	return true
}

build_content_type :: proc(key: string) -> string {
	if module_script(key) {
		return "text/javascript; charset=utf-8"
	}
	return assets.asset_content_type(key)
}

ARCHIVE_SUFFIX :: ".saba-build.json"
STAGING_SUFFIX :: ".saba-build.json.staging"
// A staging file this old belongs to a writer that died before its rename.
STAGING_GRACE :: 15 * time.Minute
DEFAULT_ARCHIVE_MAX_AGE :: 7 * 24 * time.Hour
DEFAULT_ARCHIVE_MAX_COUNT :: 8

Retained_Build :: struct {
	id:         string,
	files:      map[string]string,
	// Unix seconds at which a later build first found this generation
	// superseded. Zero while it has only ever been the active one.
	retired_at: i64,
}

@(private)
Archive_Candidate :: struct {
	id, path:   string,
	retired_at: i64,
	stamp:      bool, // retired_at was assigned by this build and must be stored
}

@(private)
archive_id_ok :: proc(id: string) -> bool {
	if id == "" || len(id) > 64 {
		return false
	}
	for c in transmute([]u8)id {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-') {
			return false
		}
	}
	return true
}

// Reads and checks one archive. Every failure is a reason to ignore the file,
// never a reason to refuse the build that found it.
@(private)
read_archive :: proc(
	path, id: string,
	limit: int,
	allocator: mem.Allocator,
) -> (
	archive: Retained_Build,
	reason: string,
) {
	bytes, read := assets.read_limited(path, limit, allocator)
	#partial switch read.kind {
	case .None:
	case .Limit_Exceeded:
		return {}, fmt.tprintf("it exceeds the limit of %d bytes", limit)
	case .Open_Failed:
		return {}, fmt.tprintf("it could not be opened (%v)", read.io)
	case:
		return {}, fmt.tprintf("it could not be read (%v %v)", read.kind, read.io)
	}
	if json.unmarshal(bytes, &archive, allocator = allocator) != nil {
		return {}, "it is not a complete build archive"
	}
	if archive.id != id {
		return {}, "its name does not match the generation it holds"
	}
	for key in archive.files {
		if !strings.has_prefix(key, "/") || strings.contains(key, "//") || strings.contains_any(key, "\\?#") {
			return {}, "it holds a file that is not a module path"
		}
	}
	return archive, ""
}

// Durable replace: the bytes reach storage before the name does.
@(private)
write_archive :: proc(directory: string, archive: Retained_Build, scratch: mem.Allocator) -> bool {
	data, json_err := json.marshal(archive, allocator = scratch)
	if json_err != nil {
		return false
	}
	nonce: [8]u8
	crypto.rand_bytes(nonce[:])
	final := fmt.aprintf("%s/%s%s", directory, archive.id, ARCHIVE_SUFFIX, allocator = scratch)
	// Two processes preparing the same generation must not share a staging file.
	temp := fmt.aprintf(
		"%s/%s.%s%s",
		directory,
		archive.id,
		hex_string(nonce[:], scratch),
		STAGING_SUFFIX,
		allocator = scratch,
	)
	file, open_err := os.open(temp, {.Write, .Create, .Excl}, os.Permissions_Default_File)
	if open_err != nil {
		return false
	}
	written := 0
	for written < len(data) {
		n, write_err := os.write(file, data[written:])
		if write_err != nil || n <= 0 {
			break
		}
		written += n
	}
	stored := written == len(data) && os.sync(file) == nil
	os.close(file)
	if !stored || os.rename(temp, final) != nil {
		os.remove(temp)
		return false
	}
	return true
}

// Publishes this generation's modules for later builds and loads the retained
// ones. Superseded generations are dropped once `retention` says so, and a file
// this build cannot use is reported and skipped.
archive_build :: proc(
	build: ^Build_Cache,
	files: map[string]string,
	directory: string,
	retention: Archive_Retention,
	allocator: mem.Allocator,
) -> bool {
	max_age, max_count, max_bytes := retention.max_age, retention.max_count, retention.max_archive_bytes
	if max_age == 0 {
		max_age = DEFAULT_ARCHIVE_MAX_AGE
	}
	if max_count == 0 {
		max_count = DEFAULT_ARCHIVE_MAX_COUNT
	}
	if max_bytes <= 0 || max_bytes > assets.FILE_BYTES_MAX {
		max_bytes = assets.FILE_BYTES_MAX
	}
	if err := os.make_directory_all(directory); err != nil && !os.is_dir(directory) {
		log.errorf("Could not create build archive directory %s: %v", directory, err)
		return false
	}
	handle, err := os.open(directory)
	if err != nil {
		log.errorf("Could not open build archive directory %s: %v", directory, err)
		return false
	}
	defer os.close(handle)
	// Listings and rejected or expired archives never enter the build's storage.
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	listing: mem.Dynamic_Arena
	mem.dynamic_arena_init(&listing)
	defer mem.dynamic_arena_destroy(&listing)
	names := mem.dynamic_arena_allocator(&listing)
	entries, list_err := os.read_directory(handle, -1, names)
	if list_err != nil {
		log.errorf("Could not list build archive directory %s: %v", directory, list_err)
		return false
	}
	now := time.now()
	seconds := time.to_unix_seconds(now)
	candidates := make([dynamic]Archive_Candidate, names)
	for file in entries {
		if file.type != .Regular {
			continue
		}
		if strings.has_suffix(file.name, STAGING_SUFFIX) {
			if time.diff(file.modification_time, now) > STAGING_GRACE {
				if os.remove(file.fullpath) == nil {
					log.infof("Removed abandoned build archive staging file %s", file.fullpath)
				}
			}
			continue
		}
		if !strings.has_suffix(file.name, ARCHIVE_SUFFIX) {
			continue
		}
		id := file.name[:len(file.name) - len(ARCHIVE_SUFFIX)]
		if id == build.id {
			continue // rewritten below as the active generation
		}
		if !archive_id_ok(id) {
			log.warnf("Ignoring build archive %s: its name is not a generation", file.fullpath)
			continue
		}
		mem.dynamic_arena_free_all(&arena)
		archive, reason := read_archive(file.fullpath, id, max_bytes, scratch)
		if reason != "" {
			log.warnf("Ignoring build archive %s: %s", file.fullpath, reason)
			continue
		}
		candidate := Archive_Candidate{id = id, path = file.fullpath, retired_at = archive.retired_at}
		if candidate.retired_at <= 0 || candidate.retired_at > seconds {
			// First seen superseded now; its retention period starts here.
			candidate.retired_at = seconds
			candidate.stamp = true
		}
		if max_age > 0 && time.Duration(seconds - candidate.retired_at) * time.Second > max_age {
			if remove_err := os.remove(file.fullpath); remove_err != nil {
				log.warnf("Could not remove expired build archive %s: %v", file.fullpath, remove_err)
			} else {
				log.infof("Removed build archive %s: retired longer than %v", file.fullpath, max_age)
			}
			continue
		}
		append(&candidates, candidate)
	}
	slice.sort_by(candidates[:], proc(a, b: Archive_Candidate) -> bool {
		return a.retired_at > b.retired_at || (a.retired_at == b.retired_at && a.id < b.id)
	})
	for candidate, index in candidates {
		if max_count > 0 && index >= max_count {
			if remove_err := os.remove(candidate.path); remove_err != nil {
				log.warnf("Could not remove surplus build archive %s: %v", candidate.path, remove_err)
			} else {
				log.infof("Removed build archive %s: more than %d generations retained", candidate.path, max_count)
			}
			continue
		}
		mem.dynamic_arena_free_all(&arena)
		archive, reason := read_archive(candidate.path, candidate.id, max_bytes, scratch)
		if reason != "" {
			log.warnf("Ignoring build archive %s: %s", candidate.path, reason)
			continue
		}
		if candidate.stamp {
			archive.retired_at = candidate.retired_at
			if !write_archive(directory, archive, scratch) {
				// Still served by this process; a later build restarts its period.
				log.warnf("Could not record the retirement of build archive %s", candidate.path)
			}
		}
		for key, previous in archive.files {
			url := fmt.aprintf("%s%s%s", BUILD_PATH, archive.id, key, allocator = allocator)
			source, clone_err := strings.clone(previous, allocator)
			if clone_err != nil {
				log.error("Could not allocate a retained build module")
				return false
			}
			build.files[url], _ = assets.prepare_encoded_representation(
				transmute([]u8)source,
				build_content_type(key),
				allocator,
				level = assets.RETAINED_BROTLI_LEVEL,
			)
		}
	}
	mem.dynamic_arena_free_all(&arena)
	if !write_archive(directory, Retained_Build{id = build.id, files = files}, scratch) {
		log.errorf("Could not write build archive %s/%s%s", directory, build.id, ARCHIVE_SUFFIX)
		return false
	}
	// Make the new names durable too. Not every filesystem can sync a directory.
	_ = os.sync(handle)
	return true
}

@(private)
late_generations :: proc(
	build: Build_Cache,
	directory: string,
	retention: Archive_Retention,
	allocator: mem.Allocator,
) -> ^Late_Generations {
	late := new(Late_Generations, allocator)
	late.directory = strings.clone(directory, allocator)
	late.interval = retention.rescan_interval
	if late.interval == 0 {
		late.interval = DEFAULT_ARCHIVE_RESCAN_INTERVAL
	}
	late.max_age = retention.max_age
	if late.max_age == 0 {
		late.max_age = DEFAULT_ARCHIVE_MAX_AGE
	}
	late.max_bytes = retention.max_archive_bytes
	if late.max_bytes <= 0 || late.max_bytes > assets.FILE_BYTES_MAX {
		late.max_bytes = assets.FILE_BYTES_MAX
	}
	late.max_count = retention.max_count
	if late.max_count == 0 {
		late.max_count = DEFAULT_ARCHIVE_MAX_COUNT
	}
	if late.max_count < 0 || late.max_count > LATE_GENERATIONS_MAX {
		late.max_count = LATE_GENERATIONS_MAX
	}
	// Late storage, the held set among it, is the process heap's: the cache's
	// own allocator is not for request threads.
	mem.dynamic_arena_init(&late.arena, rt.heap_allocator(), rt.heap_allocator())
	storage := mem.dynamic_arena_allocator(&late.arena)
	late.held = make(map[string]bool, storage)
	for url in build.files {
		if id, ok := build_url_generation(url); ok && id not_in late.held {
			late.held[strings.clone(id, storage)] = true
		}
	}
	late.held[strings.clone(build.id, storage)] = true
	return late
}

@(private)
build_url_generation :: proc(url: string) -> (id: string, ok: bool) {
	if !strings.has_prefix(url, BUILD_PATH) {
		return "", false
	}
	rest := url[len(BUILD_PATH):]
	slash := strings.index_byte(rest, '/')
	if slash <= 0 {
		return "", false
	}
	return rest[:slash], archive_id_ok(rest[:slash])
}

// Admits a lookup of id unless it, or LATE_ATTEMPTS other generations, were
// looked for within the interval. The caller holds late.mu.
@(private)
late_attempt_admitted :: proc(late: ^Late_Generations, id: string) -> bool {
	now := time.tick_now()
	slot := -1
	for &attempt, index in late.attempts {
		if attempt.length == len(id) && string(attempt.id[:attempt.length]) == id {
			if time.tick_diff(attempt.at, now) < late.interval {
				return false
			}
			slot = index
			break
		}
		if slot < 0 && (attempt.length == 0 || time.tick_diff(attempt.at, now) >= late.interval) {
			slot = index
		}
	}
	if slot < 0 {
		return false
	}
	attempt := &late.attempts[slot]
	attempt.length = copy(attempt.id[:], id)
	attempt.at = now
	return true
}

// A request for a generation this process does not hold reads that one archive
// file on the request's thread, with the limits and skip-and-warn rules of
// preparation. Only real archive files cost more than a stat, and each is loaded
// once, up to the retention count.
@(private)
late_build_file :: proc(late: ^Late_Generations, url: string) -> (assets.Prepared_Representation, bool) {
	id, valid := build_url_generation(url)
	if !valid {
		return {}, false
	}
	sync.mutex_lock(&late.mu)
	defer sync.mutex_unlock(&late.mu)
	storage := mem.dynamic_arena_allocator(&late.arena)
	rep, found := late.files[url]
	encode_body: []u8
	encode_content_type: string
	// Empty on a later encode: that entry was inserted under its arena URL.
	stored_url: string
	should_encode := false
	if found {
		if late.identity_pending[url] {
			encode_body = rep.body
			encode_content_type = rep.content_type
			should_encode = true
		} else {
			return rep, true
		}
	} else {
		if late.held[id] || !late_attempt_admitted(late, id) {
			return {}, false
		}
		scratch_arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&scratch_arena)
		defer mem.dynamic_arena_destroy(&scratch_arena)
		scratch := mem.dynamic_arena_allocator(&scratch_arena)
		path := fmt.aprintf("%s/%s%s", late.directory, id, ARCHIVE_SUFFIX, allocator = scratch)
		if entry_type(path) != .Regular {
			return {}, false
		}
		if late.loaded >= late.max_count {
			log.warnf(
				"Ignoring build archive %s: %d generations were already loaded after preparation",
				path,
				late.loaded,
			)
			return {}, false
		}
		archive, reason := read_archive(path, id, late.max_bytes, scratch)
		if reason != "" {
			log.warnf("Ignoring build archive %s: %s", path, reason)
			return {}, false
		}
		seconds := time.to_unix_seconds(time.now())
		if late.max_age > 0 &&
		   archive.retired_at > 0 &&
		   time.Duration(seconds - archive.retired_at) * time.Second > late.max_age {
			log.warnf("Ignoring build archive %s: retired longer than %v", path, late.max_age)
			return {}, false
		}
		if late.files == nil {
			late.files = make(map[string]assets.Prepared_Representation, storage)
			late.identity_pending = make(map[string]bool, storage)
		}
		for key, previous in archive.files {
			owned_url := fmt.aprintf("%s%s%s", BUILD_PATH, id, key, allocator = storage)
			source, clone_err := strings.clone(previous, storage)
			if owned_url == "" || clone_err != nil {
				log.errorf("Could not allocate build archive %s", path)
				return {}, false
			}
			if owned_url == url {
				encode_body = transmute([]u8)source
				encode_content_type = build_content_type(key)
				// The request path dies with the request; the map key must not.
				stored_url = owned_url
				should_encode = true
				found = true
			} else {
				identity := assets.prepare_representation(transmute([]u8)source, build_content_type(key))
				identity.prepared = true
				late.files[owned_url] = identity
				late.identity_pending[owned_url] = true
			}
		}
		owned_id, _ := strings.clone(id, storage)
		late.held[owned_id] = true
		late.loaded += 1
		log.infof("Loaded build archive %s written after this process prepared", path)
	}
	if should_encode {
		rep, _ = assets.prepare_encoded_representation(
			encode_body,
			encode_content_type,
			storage,
			level = assets.RETAINED_BROTLI_LEVEL,
		)
		// Updating an existing entry keeps the key it was inserted with.
		if stored_url == "" {
			stored_url = url
		}
		late.files[stored_url] = rep
		delete_key(&late.identity_pending, stored_url)
		found = true
	}
	return rep, found
}

serve_build_asset :: proc(request: ^Request, cache: Page_Cache) -> (Response, bool) {
	if !strings.has_prefix(request.path, BUILD_PATH) {
		return {}, false
	}
	if request.method != "GET" && request.method != "HEAD" {
		return core.not_found(request), true
	}
	path, valid := document_path(request.path, request.allocator)
	rep, found := cache.build.files[path]
	if valid && !found && cache.build.late != nil {
		rep, found = late_build_file(cache.build.late, path)
	}
	if !valid || !found {
		// Another process may hold this generation, or it has retired. Neither
		// answer may be remembered for a URL that is immutable where it exists.
		return core.make_response(
				request,
				.Not_Found,
				{{"Content-Type", "text/plain; charset=utf-8"}, {"Cache-Control", "no-store"}, assets.NOSNIFF},
				transmute([]u8)string("Not Found"),
			),
			true
	}
	return assets.prepared_representation_response(request, &rep, .Immutable), true
}

serve_document :: proc(request: ^Request, doc: Compiled_Document, development := false) -> Response {
	if authorize := doc.config.authorize; authorize != nil {
		denial, allowed := authorize(doc.config.data, request)
		if !allowed {
			return denial
		}
	}
	if doc.failed {
		return core.make_response(
			request,
			.Service_Unavailable,
			{
				{"Content-Type", "text/plain; charset=utf-8"},
				{"Cache-Control", "no-store"},
				{"Retry-After", "60"},
				assets.NOSNIFF,
			},
			transmute([]u8)string("Service Unavailable"),
		)
	}
	lang := doc.config.variants[0].language
	if select_language := doc.config.language; select_language != nil {
		if selected := select_language(doc.config.data, request); selected in doc.variants {
			lang = selected
		}
	}
	rep := doc.variants[lang]
	policy := assets.Prepared_Cache_Policy.Revalidate
	if development || !doc.config.revalidate {
		policy = .Private_No_Store if doc.config.authorize != nil else .No_Store
	} else if doc.config.authorize != nil {
		policy = .Private_Revalidate
	}
	vary := doc.config.vary
	if vary == "" && doc.config.language != nil {
		// No-store negotiation may inspect arbitrary application headers. Revalidating
		// routes must instead declare their selectors at build time.
		vary = "*"
	}
	if development {
		// The application inserts its reload client before core content coding.
		rep = {body = rep.body, content_type = rep.content_type}
	}
	return assets.prepared_representation_response(request, &rep, policy, vary)
}
