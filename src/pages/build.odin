package saba_pages

import assets "../assets"
import core "../core"
import jsx "../jsx"
import modules "../modules"
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:path/slashpath"
import "core:slice"
import "core:strings"

BUILD_PATH :: "/__saba/build/"
BUILD_START :: #load("template-entry.js", string)
REPORT_URL :: "/__saba/report.js"
ACTIONS_URL :: "/__saba/actions.js"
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
	// The layout this page shows in, by its name in Template_Build.layouts,
	// or "" for none. The layout is attached to its own host, so host is unset.
	layout:     string,
	variants:   []Template_Variant, // first is the default
	// Both hooks receive data, as a core handler does.
	language:   proc(data: rawptr, request: ^Request) -> string,
	authorize:  proc(data: rawptr, request: ^Request) -> (denial: Response, allowed: bool),
	data:       rawptr,
	// The document revalidates by ETag (private when authorize is set), so a
	// return visit or a prefetch costs a 304. no_store answers in full each
	// time. A page with language and no vary is no-store either way: a cache
	// could not know what selects its representation.
	no_store:   bool,
	vary:       string, // headers the application uses to select the representation
	host:       Page_Host,
	// HTML added to this page's head, after the build's head.
	head:       string,
	// Modules to preload beyond the page's static imports, such as one it
	// imports dynamically or one an external module loads. Each is resolved as
	// an import written in the variant's module_url; a build module brings its
	// own static imports with it. One that does not resolve fails the build.
	preload:    []string,
	// The data the page asks for as it starts, by same-origin path, such as
	// "/api/users/" + id. Called for each request the page answers, after
	// authorize. A browser that takes a fetch preload for the page's own
	// get() (one that sends Sec-CH-UA) is told by a Link header to fetch
	// each with the document, so the answer is on its way before the page's
	// script has loaded. Others fetch it from the page as before: a preload
	// they cannot match would be asked for twice.
	starts:     proc(data: rawptr, request: ^Request) -> []string,
}

// At most this many starts become preloads, so the Link header stays small.
STARTS_MAX :: 16

// The recovery link is in the document before any script runs, so it still
// works when the entry never loads. It stays invisible for four seconds
// unless startup fails first; a page that starts in time never shows it. A
// reader without script never sees it: reloading would not start the page.
// The rule is a build file, not an inline <style>, so a Content-Security-Policy
// of style-src 'self' allows it. Like the build's modules it is immutable under
// the generation's URL, and the page links it from the head so it applies
// before the link is first painted.
RECOVERY_STYLESHEET_PATH :: "/__saba/recover.css"
RECOVERY_STYLESHEET :: `@keyframes saba-recover{from{visibility:hidden}to{visibility:visible}}[data-saba-recover]{animation:saba-recover 0s 4s both}@media (scripting:none){[data-saba-recover]{display:none}}`
// A navigation between two of the build's pages cross-fades; a reader who
// asks for reduced motion sees the new page at once.
VIEW_TRANSITION_RULES :: `@view-transition{navigation:auto}@media (prefers-reduced-motion:reduce){@view-transition{navigation:none}}`

// The build's prefetch rules, served as a build file and named by each
// document's Speculation-Rules header, so no inline script is needed.
SPECULATION_RULES_PATH :: "/__saba/speculation-rules.json"

Prefetch :: enum {
	Hover, // a link to a page is prefetched once the pointer rests on it
	Off,
}

View_Transitions :: enum {
	Cross_Fade,
	Off, // the application's own CSS decides
}

// Where a move in a layout reads the description of the page it opens.
Navigation :: enum {
	// From the page's own route, which runs authorize, language and starts.
	Server,
	// From a build file, so the documents and the build files can be served by
	// any static host. A page in a layout may then have none of the three.
	Files,
}

// Saba writes these itself; an application head may not.
HEAD_REFUSED :: [?]string{"<title", "<base", "<meta charset", "<html", "</head", "<body"}
HEAD_MAX_BYTES :: 64 * 1024

Template_Build :: struct {
	pages:               []Compiled_Page,
	// The layouts compiled and legacy pages name. A link between two pages of
	// one layout opens in place: only the page is replaced.
	layouts:             []Page_Layout,
	// Paths no page answers, so a link to one is never opened in a layout: an
	// exact path, or a prefix ending in /. The application adds its
	// handler_routes and its asset mounts.
	reserved_paths:      []string,
	// The module pages import as "saba/actions". The application sets it from
	// its actions (see actions.client_module); empty exports nothing, so an
	// import of any action fails the build.
	actions_module:      string,
	// HTML added to the head of every compiled page: stylesheets, favicons,
	// color-scheme, font preloads, a script that must run before first paint.
	// It is trusted markup and is not escaped. Each page and variant may add
	// more; the order is build, page, variant, then Saba's module preloads.
	head:                string,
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
	// Compiled pages send uncaught errors and unhandled rejections to
	// POST /__saba/errors, where the server reads each stack back to the
	// sources through the kept maps and logs it, or hands it to on_report.
	client_errors:       Client_Error_Reports,
	// Chromium prefetches a link to one of the build's pages once the pointer
	// rests on it, or as it is pressed (Speculation Rules, moderate). Only
	// page routes are named, and only as a prefetch: no page's script runs
	// before the reader opens it. Other browsers ignore the rules.
	prefetch:            Prefetch,
	// Paths never prefetched, beside /__saba/: an exact path, or a prefix
	// ending in /. The application adds its handler_routes, which a catch-all
	// page would otherwise cover. A link can opt out with data-saba-no-prefetch.
	prefetch_exclude:    []string,
	// Navigations between the build's pages cross-fade (cross-document View
	// Transitions), except under prefers-reduced-motion.
	view_transitions:    View_Transitions,
	// What describes a page to a move in its layout: the running server, or a
	// file of the build for each route and language.
	navigation:          Navigation,
}

Compiled_Document :: struct {
	config:   Compiled_Page,
	// The page's source could not be read, compiled or linked; it answers 503.
	failed:   bool,
	variants: map[string]assets.Prepared_Representation,
	// The URL of the build's prefetch rules; empty without them.
	speculation_rules: string,
	// By language, for a page in a layout.
	placements: map[string]Page_Placement,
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
	// Of a page in a layout, for its description.
	layout, title, data:    string,
	frame:                  int,
	description:            string,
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
	linker.input[ACTIONS_URL] = config.actions_module
	linker.input["/__saba/template-entry.js"] = BUILD_START
	linker.input[REPORT_URL] = REPORT
	if len(config.layouts) > 0 {
		linker.input[NAVIGATION_URL] = NAVIGATION
		linker.input[NAVIGATION_TABLE_URL] = "export const table = {};\n"
	}
	layouts, layouts_ok := build_layouts(&linker, &input_maps, config, l, allocator)
	if !layouts_ok {
		return false
	}
	frames := make([dynamic]Page_Frame)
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
		layout, has_layout := layouts[page.layout]
		if page.layout != "" && !has_layout {
			log.errorf("Compiled page %s names layout %q, which Template_Build.layouts does not declare", page.path, page.layout)
			return false
		}
		if has_layout && page.host != .Element {
			log.errorf("Compiled page %s: layout %s places it, so the page names no host", page.path, page.layout)
			return false
		}
		if has_layout && config.navigation == .Files {
			if hook := request_hook(page); hook != "" {
				log.errorf("Compiled page %s: %s needs a request, and with navigation = .Files a move in layout %s makes none", page.path, hook, page.layout)
				return false
			}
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
			frame: ^Built_Layout_Variant
			if has_layout {
				found: bool
				frame, found = layout_variant(layout, variant.language)
				if !found {
					log.errorf("Layout %s has no variant for language %s of compiled page %s", page.layout, variant.language, page.path)
					return false
				}
				if frame.failed {
					failed = true
				}
			}
			head := strings.concatenate({config.head, frame.head if frame != nil else "", page.head, variant.head})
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
				script, valid_data := embedded_json(variant.data, "data-saba-data", allocator)
				if !valid_data {
					log.errorf("Compiled page %s (%s): data is not valid JSON", page.path, variant.language)
					return false
				}
				data_script = script
			}
			if frame != nil {
				data_script = strings.concatenate({data_script, frame.data_script})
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
			placement := 0
			if frame != nil {
				placement = frame_index(&frames, {page.layout, variant.language, head, false})
				linker.input[start] = fmt.aprintf(
					"import {{openPage}} from %s;\nimport {{table}} from %s;\nimport {{__sabaAttach as attachLayout}} from %s;\nimport Page, {{__sabaAttach as attachPage}} from %s;\nopenPage({{generation: %s, route: %s, language: %s, frame: %d, table, attachLayout, attachPage, Page}});",
					js_literal(NAVIGATION_URL, allocator),
					js_literal(NAVIGATION_TABLE_URL, allocator),
					js_literal(frame.view, allocator),
					js_literal(view, allocator),
					js_literal(placeholder, allocator),
					js_literal(pattern, allocator),
					js_literal(variant.language, allocator),
					placement,
				)
			} else do linker.input[start] = fmt.aprintf(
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
			html := template.html
			if frame != nil {
				html = strings.concatenate({frame.html_before, html, frame.html_after})
			}
			host := layout.config.host if frame != nil else page.host
			host_open, host_close := `<body><div id="app" data-saba-host `, `</div>`
			if host == .Body {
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
						"" if host == .Body || no_script_page(html) else ` aria-busy="true"`,
						placeholder,
						page_attribute(pattern, allocator),
						"" if config.client_errors.disabled else " data-saba-report",
						html,
						host_close,
						page_attribute(variant.recovery_label, allocator),
						data_script,
					),
					tail = "</body></html>",
					start = start,
					extra = extra[:],
					urls = urls[:],
					layout = page.layout,
					title = template.title,
					data = variant.data,
					frame = placement,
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
	if !add_legacy_pages(cache, &linker, &pending, &configs, &failed_pages, layouts, &frames, placeholder, config, allocator) {
		return false
	}

	// Every page that linked is bundled at once. A failed page's modules have
	// already left the linker, so nothing of it reaches the bundle.
	served := make(map[string]string)
	served[RECOVERY_STYLESHEET_PATH] = RECOVERY_STYLESHEET
	if config.view_transitions == .Cross_Fade {
		served[RECOVERY_STYLESHEET_PATH] = RECOVERY_STYLESHEET + VIEW_TRANSITION_RULES
	}
	prefetched := config.prefetch == .Hover && len(configs) > len(failed_pages)
	if prefetched {
		served[SPECULATION_RULES_PATH] = speculation_rules(configs, failed_pages, config.prefetch_exclude, allocator)
	}
	routes: []string
	if len(frames) > 0 {
		routes = routes_in_order(configs, patterns[:], allocator)
		if NAVIGATION_TABLE_URL in linker.output {
			linker.output[NAVIGATION_TABLE_URL] = navigation_table(routes, pending[:], config, placeholder, allocator)
		}
		if prefetched {
			for _, i in frames {
				served[layout_rules_path(i, allocator)] = layout_speculation_rules(routes, failed_pages, pending[:], i, config.prefetch_exclude, allocator)
			}
		}
	}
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
		// A map embeds the JSX, so only development serves it. A release keeps
		// its maps on the server (Build_Cache.source_maps) to read error reports.
		serve_maps := development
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
			entry_url := build_asset_url(prefix, entry, allocator)
			preloads := page_preloads(by_key, module_file, linker.mapped, prefix, entry, document.extra, document.urls)
			if document.layout != "" {
				document.description = page_description(document, placeholder, entry_url, preloads, allocator)
				if config.navigation == .Files {
					served[description_path(document, allocator)] = strings.concatenate({document.description, "}"})
				}
			}
			document.html = fmt.aprintf(
				`%s%s%s<script type="module" src="%s"%s></script>%s`,
				document.head,
				preload_tags(preloads),
				document.body,
				page_attribute(entry_url, allocator),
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
		if document.layout != "" {
			hash_generation_text(&hasher, document.description, placeholder)
			total += len(document.description)
		}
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
	rules := fmt.aprintf("%s%s%s", BUILD_PATH, id, SPECULATION_RULES_PATH) if prefetched else ""
	for pattern, page in configs {
		build.documents[pattern] = {
			config            = page,
			failed            = failed_pages[pattern],
			variants          = make(map[string]assets.Prepared_Representation),
			speculation_rules = rules,
			placements        = make(map[string]Page_Placement),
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
		if document.layout != "" {
			description, _ := strings.replace_all(document.description, placeholder, id)
			doc.placements[document.language] = {
				description       = description,
				speculation_rules = fmt.aprintf("%s%s%s", BUILD_PATH, id, layout_rules_path(document.frame, allocator)) if prefetched else "",
			}
		}
	}
	for key in keys {
		source, _ := strings.replace_all(served[key], placeholder, id)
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
	layouts: map[string]Built_Layout,
	frames: ^[dynamic]Page_Frame,
	placeholder: string,
	config: Template_Build,
	allocator: mem.Allocator,
) -> bool {
	if len(cache.modules) == 0 {
		return true
	}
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
	layout, has_layout := layouts[cache.mount.layout]
	if cache.mount.layout != "" && !has_layout {
		log.errorf("Pages name layout %q, which Template_Build.layouts does not declare", cache.mount.layout)
		return false
	}
	head := cache.shell[:head_end]
	before_entry := cache.shell[head_end:at]
	frame: ^Built_Layout_Variant
	if has_layout {
		frame, _ = layout_variant(layout, LEGACY_LANGUAGE)
		if layout.config.host != .Element {
			log.errorf("Layout %s attaches to body, but the pages of a shell mount in #app", cache.mount.layout)
			return false
		}
		head = strings.concatenate({head, frame.head})
		before_entry = strings.concatenate({before_entry, frame.data_script})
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
		placement := 0
		if has_layout {
			placement = frame_index(frames, {cache.mount.layout, LEGACY_LANGUAGE, head, true})
			linker.input[start] = fmt.aprintf(
				"import {{openPage}} from %s;\nimport {{table}} from %s;\nimport Layout from %s;\nimport * as page from %s;\nopenPage({{legacy: true, generation: %s, route: %s, language: \"\", frame: %d, table, Layout, Page: page.default, title: page.title}});",
				js_literal(NAVIGATION_URL, allocator),
				js_literal(NAVIGATION_TABLE_URL, allocator),
				js_literal(frame.view, allocator),
				js_literal(module, allocator),
				js_literal(placeholder, allocator),
				js_literal(route, allocator),
				placement,
			)
		}
		variants := make([]Template_Variant, 1, allocator)
		variants[0] = {language = LEGACY_LANGUAGE}
		configs[route] = {path = route, variants = variants}
		if (has_layout && frame.failed) || !link_module(linker, start) {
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
				head = head,
				body = before_entry,
				tail = cache.shell[at + len(marker):],
				script_attributes = fmt.aprintf(
					` data-saba-page data-generation="%s" data-route="%s"%s`,
					placeholder,
					page_attribute(route, allocator),
					"" if config.client_errors.disabled else " data-saba-report",
				),
				start = start,
				layout = cache.mount.layout,
				frame = placement,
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

// The map of a mount module's compilation from JSX or TypeScript. The source
// is read again from the mount; a module written as JavaScript has none.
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
	stem := key[:len(key) - len(".js")]
	relative, path: string
	source: []u8
	found := false
	// At most one source compiles to a name: the mount refuses a collision.
	for suffix in ([]string{".jsx", ".tsx", ".ts"}) {
		relative = fmt.tprintf("%s%s", stem, suffix)
		path = relative
		if len(mount.mount.files) > 0 {
			for file in mount.mount.files {
				if file.name == relative {
					source, found = file.data, true
					break
				}
			}
		} else {
			path = fmt.tprintf("%s/%s", mount.mount.directory, relative)
			read: assets.Read_Error
			source, read = assets.read_limited(path, max_bytes, allocator)
			found = read.kind == .None
		}
		if found {
			break
		}
	}
	if !found {
		return {}, false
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
) -> []string {
	visited := make(map[string]bool, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	preloads := make([dynamic]string)
	linked := make(map[string]bool, context.temp_allocator)
	link :: proc(preloads: ^[dynamic]string, linked: ^map[string]bool, url: string) {
		if url in linked {
			return
		}
		linked[url] = true
		append(preloads, url)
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
		link(&preloads, &linked, build_asset_url(prefix, key, context.allocator))
	}
	for key in order {
		if file, found := files[key]; found {
			for module in file.modules {
				for url in mapped[module] {
					link(&preloads, &linked, url)
				}
			}
		}
	}
	for url in urls {
		link(&preloads, &linked, url)
	}
	return preloads[:]
}

preload_tags :: proc(urls: []string) -> string {
	tags := strings.builder_make()
	for url in urls {
		fmt.sbprintf(&tags, `<link rel="modulepreload" href="%s">`, page_attribute(url, context.temp_allocator))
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
	if key == SPECULATION_RULES_PATH || strings.has_prefix(key, "/__saba/speculation-rules-") {
		return "application/speculationrules+json"
	}
	if module_script(key) {
		return "text/javascript; charset=utf-8"
	}
	return assets.asset_content_type(key)
}

serve_build_asset :: proc(request: ^Request, cache: Page_Cache) -> (Response, bool) {
	if !strings.has_prefix(request.path, BUILD_PATH) {
		return {}, false
	}
	if request.method != .GET && request.method != .HEAD {
		return core.not_found(request), true
	}
	path, valid := document_path(request.path, request.allocator)
	rep, found := cache.build.files[path]
	if !valid || !found {
		// A generation that has retired. The answer may not be remembered for
		// a URL that is immutable where it exists.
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
	if development || doc.config.no_store || (doc.config.language != nil && doc.config.vary == "") {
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
	placement, placed := doc.placements[lang]
	if placed {
		// The same address also answers moves within the layout.
		if vary != "*" {
			vary = NAVIGATE_HEADER if vary == "" else fmt.aprintf("%s, %s", vary, NAVIGATE_HEADER, allocator = request.allocator)
		}
		if request.method == .GET && core.header_value(request, NAVIGATE_HEADER) != "" {
			return serve_description(request, doc, placement.description, vary)
		}
	}
	rules := placement.speculation_rules if placed else doc.speculation_rules
	if development {
		// The application inserts its reload client before core content coding.
		rep = {body = rep.body, content_type = rep.content_type}
	}
	if doc.config.starts == nil {
		return with_speculation_rules(request, rules, assets.prepared_representation_response(request, &rep, policy, vary))
	}
	if vary != "*" {
		vary = "Sec-CH-UA" if vary == "" else fmt.aprintf("%s, Sec-CH-UA", vary, allocator = request.allocator)
	}
	response := with_speculation_rules(request, rules, assets.prepared_representation_response(request, &rep, policy, vary))
	if response.status != .OK || core.header_value(request, "sec-ch-ua") == "" {
		return response
	}
	link := strings.builder_make(request.allocator)
	starts := page_starts(request, doc)
	if len(starts) == 0 {
		return response
	}
	for url, i in starts {
		if i > 0 {
			strings.write_string(&link, ", ")
		}
		fmt.sbprintf(&link, "<%s>; rel=preload; as=fetch; crossorigin", url)
	}
	headers := make([]core.Header, len(response.headers) + 1, request.allocator)
	copy(headers, response.headers)
	headers[len(response.headers)] = {"Link", strings.to_string(link)}
	response.headers = headers
	return response
}

// The page's starts for a request, less any that is not a same-origin path.
page_starts :: proc(request: ^Request, doc: Compiled_Document) -> []string {
	if doc.config.starts == nil {
		return nil
	}
	starts := make([dynamic]string, request.allocator)
	for url in doc.config.starts(doc.config.data, request) {
		if !start_url_ok(url) {
			log.warnf("Page %s: start %q is not a same-origin path; it is not preloaded", doc.config.path, url)
			continue
		}
		if len(starts) == STARTS_MAX {
			break
		}
		append(&starts, url)
	}
	return starts[:]
}

with_speculation_rules :: proc(request: ^Request, rules: string, response: Response) -> Response {
	if rules == "" || response.status != .OK {
		return response
	}
	response := response
	headers := make([]core.Header, len(response.headers) + 1, request.allocator)
	copy(headers, response.headers)
	headers[len(response.headers)] = {"Speculation-Rules", fmt.aprintf(`"%s"`, rules, allocator = request.allocator)}
	response.headers = headers
	return response
}

// One prefetch rule for every page route that built, as URL patterns on the
// path alone: :name stays a segment, *name is the rest, *name? may be none.
speculation_rules :: proc(
	configs: map[string]Compiled_Page,
	failed: map[string]bool,
	exclude: []string,
	allocator: mem.Allocator,
) -> string {
	routes := make([dynamic]string, context.temp_allocator)
	for pattern in configs {
		if !failed[pattern] {
			append(&routes, url_pattern(pattern))
		}
	}
	slice.sort(routes[:])
	excluded := excluded_patterns(exclude)
	out := strings.builder_make(allocator)
	write_any :: proc(out: ^strings.Builder, paths: []string) {
		strings.write_string(out, `{"or":[`)
		for path, i in paths {
			if i > 0 {
				strings.write_byte(out, ',')
			}
			strings.write_string(out, `{"href_matches":{"pathname":`)
			strings.write_string(out, js_literal(path, context.temp_allocator))
			strings.write_string(out, "}}")
		}
		strings.write_string(out, "]}")
	}
	strings.write_string(&out, `{"prefetch":[{"source":"document","where":{"and":[`)
	write_any(&out, routes[:])
	strings.write_string(&out, `,{"not":`)
	write_any(&out, excluded)
	strings.write_string(&out, `},{"not":{"selector_matches":"[data-saba-no-prefetch]"}}]},"eagerness":"moderate"}]}`)
	return strings.to_string(out)
}

// The path patterns no rule prefetches.
excluded_patterns :: proc(exclude: []string) -> []string {
	excluded := make([dynamic]string, context.temp_allocator)
	append(&excluded, "/__saba/*")
	for path in exclude {
		escaped := url_pattern_literal(path)
		append(&excluded, strings.concatenate({escaped, "*"}, context.temp_allocator) if strings.has_suffix(path, "/") else escaped)
	}
	return excluded[:]
}

url_pattern_literal :: proc(path: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	for c in path {
		if strings.contains_rune(`\:*?+(){}`, c) {
			strings.write_byte(&out, '\\')
		}
		strings.write_rune(&out, c)
	}
	return strings.to_string(out)
}

url_pattern :: proc(route: string) -> string {
	if route == "/" {
		return "/"
	}
	out := strings.builder_make(context.temp_allocator)
	for segment, i in strings.split(route[1:], "/", context.temp_allocator) {
		switch {
		case strings.has_prefix(segment, ":"):
			// Named by position, so a parameter's name never has to be a valid
			// pattern name. Chromium refuses regular-expression groups here.
			fmt.sbprintf(&out, "/:p%d", i)
		case strings.has_suffix(segment, "?") && strings.has_prefix(segment, "*"):
			strings.write_string(&out, "{/*}?")
		case strings.has_prefix(segment, "*"):
			strings.write_string(&out, "/*")
		case:
			strings.write_byte(&out, '/')
			strings.write_string(&out, url_pattern_literal(segment))
		}
	}
	return strings.to_string(out)
}

// A root-absolute path the page's own get() could ask for, with nothing that
// would end or split a Link header value.
start_url_ok :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "/") || strings.has_prefix(url, "//") ||
	   strings.has_prefix(url, "/__saba/") || len(url) > 2048 {
		return false
	}
	for c in transmute([]u8)url {
		if c <= ' ' || c >= 0x7f || c == '<' || c == '>' || c == '"' || c == '\\' || c == ',' || c == ';' || c == '#' {
			return false
		}
	}
	return true
}

// A page whose served markup posts a form to a server action works without
// script, so its host is not announced as busy: without script nothing would
// ever clear the mark.
no_script_page :: proc(html: string) -> bool {
	return strings.contains(html, ` data-saba-form="`)
}
