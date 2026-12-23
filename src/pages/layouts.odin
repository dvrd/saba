package saba_pages

import assets "../assets"
import core "../core"
import jsx "../jsx"
import modules "../modules"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:path/slashpath"
import "core:slice"
import "core:strings"

NAVIGATION_URL :: "/__saba/navigation.js"
NAVIGATION :: #load("navigation.js", string)
// The build's routes, as the browser needs them to know which links open in
// the layout it shows. Written once every page is linked.
NAVIGATION_TABLE_URL :: "/__saba/navigation-table.js"
// The request header of a move within a layout. The page's route answers it
// with a description of the page instead of its document.
NAVIGATE_HEADER :: "Saba-Navigate"

// A component drawn once around the pages that name it: a link from one of
// them to another replaces the page and leaves the layout as it is. The
// component places the page with one <Page /> from "saba", in its own markup.
// It receives data (its variant's) and params (the shown page's, tracked).
Page_Layout :: struct {
	name:     string,
	// One per language of the pages that use it, or one without a language
	// for all of them. Legacy pages, which have none, take the first.
	variants: []Layout_Variant,
	// Where the layout attaches; its compiled pages leave their own host unset.
	host:     Page_Host,
	// HTML added to the head of every page of the layout, after the build's.
	head:     string,
}

Layout_Variant :: struct {
	language:                string,
	// As for a Template_Variant: a source file, or its text in source, and the
	// URL its relative imports resolve against.
	source_file, module_url: string,
	source:                  string,
	head:                    string,
	// JSON passed to the layout as props.data.
	data:                    string,
}

@(private)
Built_Layout :: struct {
	config:   Page_Layout,
	variants: []Built_Layout_Variant,
}

@(private)
Built_Layout_Variant :: struct {
	view:                    string, // the compiled module's key
	html_before, html_after: string, // around the page's
	head, data_script:       string,
	failed:                  bool, // the pages that use it answer 503
}

// A page a move can show, by language: what the server answers for it, less
// the request's own params and starts, and the prefetch rules of its document.
Page_Placement :: struct {
	description:       string,
	speculation_rules: string,
}

@(private)
build_layouts :: proc(
	linker: ^Module_Linker,
	input_maps: ^map[string]Decoded_Map,
	config: Template_Build,
	l: assets.Asset_Limits,
	allocator: mem.Allocator,
) -> (
	layouts: map[string]Built_Layout,
	ok: bool,
) {
	layouts = make(map[string]Built_Layout, allocator)
	for layout, n in config.layouts {
		if layout.name == "" {
			log.errorf("Layout %d has no name", n)
			return
		}
		if layout.name in layouts {
			log.errorf("Layout %s is declared more than once", layout.name)
			return
		}
		if len(layout.variants) == 0 {
			log.errorf("Layout %s declares no variant", layout.name)
			return
		}
		built := Built_Layout {
			config   = layout,
			variants = make([]Built_Layout_Variant, len(layout.variants), allocator),
		}
		for variant, v in layout.variants {
			for other in layout.variants[:v] {
				if other.language == variant.language {
					log.errorf("Layout %s declares language %q more than once", layout.name, variant.language)
					return
				}
			}
			if !module_url_ok(variant.module_url) {
				log.errorf("Layout %s: module URL %q must be a root-absolute .js path", layout.name, variant.module_url)
				return
			}
			if (variant.source_file == "") == (variant.source == "") {
				log.errorf("Layout %s (%s) needs a source_file or a source, not both or neither", layout.name, variant.language)
				return
			}
			view := &built.variants[v]
			view.head = strings.concatenate({layout.head, variant.head}, allocator)
			if !head_ok(view.head) || (len(config.import_map) > 0 && strings.contains(strings.to_lower(view.head, context.temp_allocator), "importmap")) {
				log.errorf("Layout %s (%s): the head is not one a page may add", layout.name, variant.language)
				return
			}
			if variant.data != "" {
				script, valid := embedded_json(variant.data, "data-saba-layout-data", allocator)
				if !valid {
					log.errorf("Layout %s (%s): data is not valid JSON", layout.name, variant.language)
					return
				}
				view.data_script = script
			}
			view.view = slashpath.join(
				{slashpath.dir(variant.module_url), fmt.aprintf("%slayout-%d-%d.js", GENERATED_VIEW_PREFIX, n, v, allocator = allocator)},
				allocator,
			)
			if view.view in linker.input {
				log.errorf("Generated module %s collides with an application module", view.view)
				return
			}
			if !build_layout_view(linker, input_maps, layout.name, variant, view, l.max_file_bytes, allocator) {
				if !config.isolate_page_failures {
					return
				}
				view.failed = true
			}
		}
		layouts[layout.name] = built
	}
	return layouts, true
}

@(private)
build_layout_view :: proc(
	linker: ^Module_Linker,
	input_maps: ^map[string]Decoded_Map,
	layout: string,
	variant: Layout_Variant,
	view: ^Built_Layout_Variant,
	limit: int,
	allocator: mem.Allocator,
) -> bool {
	source, name := variant_source(
		{language = variant.language, source_file = variant.source_file, source = variant.source, module_url = variant.module_url},
		limit,
		allocator,
	) or_return
	view_map: jsx.Source_Map
	template, diagnostic := jsx.compile_layout_template(source, name, allocator, &view_map)
	if diagnostic.message != "" {
		log.errorf("Cannot compile layout %s: %s:%d:%d: %s", layout, name, diagnostic.line, diagnostic.column, diagnostic.message)
		return false
	}
	if !template.supported {
		log.errorf("Cannot compile layout %s: %s: %s", layout, name, template.reason)
		return false
	}
	linker.input[view.view] = template.javascript
	if document, made := modules.source_map_document(view_map, source, view.view, name, allocator); made {
		if decoded, decoded_ok := decode_source_map(document, allocator); decoded_ok {
			input_maps[view.view] = decoded
		}
	}
	view.html_before = template.html[:template.outlet]
	view.html_after = template.html[template.outlet:]
	return true
}

// The layout variant for a page's language: its own, or the one for every
// language. A legacy page has no language and takes the first.
@(private)
layout_variant :: proc(layout: Built_Layout, language: string) -> (^Built_Layout_Variant, bool) {
	if language == LEGACY_LANGUAGE {
		return &layout.variants[0], true
	}
	for variant, v in layout.config.variants {
		if variant.language == language {
			return &layout.variants[v], true
		}
	}
	for variant, v in layout.config.variants {
		if variant.language == "" {
			return &layout.variants[v], true
		}
	}
	return nil, false
}

// JSON embedded in a document for a script to read.
@(private)
embedded_json :: proc(data, attribute: string, allocator: mem.Allocator) -> (string, bool) {
	if !json.is_valid(transmute([]u8)data, .JSON) {
		return "", false
	}
	// Valid JSON has < only inside strings, where \u003c means the same.
	safe, _ := strings.replace_all(data, "<", `\u003c`, allocator)
	return fmt.aprintf(`<script type="application/json" %s>%s</script>`, attribute, safe, allocator = allocator), true
}

// What stays on screen in a move: the layout and everything in the document
// that is not the page. Two pages open in place of each other only when all
// of it is equal, so a page never shows without a stylesheet its head names.
@(private)
Page_Frame :: struct {
	layout, language, head: string,
	legacy:                 bool,
}

@(private)
frame_index :: proc(frames: ^[dynamic]Page_Frame, frame: Page_Frame) -> int {
	for known, i in frames {
		if known == frame {
			return i
		}
	}
	for known in frames {
		if known.layout == frame.layout && known.language == frame.language && known.legacy == frame.legacy {
			log.warnf(
				"Pages of layout %s (%s) have different heads, so a link between them opens a document; put what they share in the layout's head",
				frame.layout,
				frame.language,
			)
			break
		}
	}
	append(frames, frame)
	return len(frames) - 1
}

// Every page route in the order the server tries them, each with the frames
// it is served in, and the paths no page answers.
@(private)
navigation_table :: proc(
	routes: []string,
	pending: []Pending_Document,
	config: Template_Build,
	placeholder: string,
	allocator: mem.Allocator,
) -> string {
	out := strings.builder_make(allocator)
	write_list :: proc(out: ^strings.Builder, name: string, paths: []string) {
		fmt.sbprintf(out, "\"%s\":[", name)
		for path, i in paths {
			fmt.sbprintf(out, "%s%s", "," if i > 0 else "", js_literal(path, context.temp_allocator))
		}
		strings.write_string(out, "]")
	}
	strings.write_string(&out, `export const table = {"routes":[`)
	for route, i in routes {
		fmt.sbprintf(&out, "%s[%s,[", "," if i > 0 else "", js_literal(route, context.temp_allocator))
		count := 0
		for document in pending {
			if document.pattern == route && document.layout != "" {
				fmt.sbprintf(&out, "%s%d", "," if count > 0 else "", document.frame)
				count += 1
			}
		}
		strings.write_string(&out, "]")
		if config.navigation == .Files {
			// The file that describes the route in each of those frames.
			strings.write_string(&out, ",[")
			count = 0
			for document in pending {
				if document.pattern == route && document.layout != "" {
					url := fmt.tprintf("%s%s%s", BUILD_PATH, placeholder, description_path(document, context.temp_allocator))
					fmt.sbprintf(&out, "%s%s", "," if count > 0 else "", js_literal(url, context.temp_allocator))
					count += 1
				}
			}
			strings.write_string(&out, "]")
		}
		strings.write_string(&out, "]")
	}
	strings.write_string(&out, "],")
	write_list(&out, "reserved", config.reserved_paths)
	strings.write_string(&out, ",")
	write_list(&out, "quiet", config.prefetch_exclude)
	fmt.sbprintf(&out, ",\"warm\":%v,\"transitions\":%v}};\n", config.prefetch == .Hover, config.view_transitions == .Cross_Fade)
	return strings.to_string(out)
}

// Page routes in the order the server tries them: exact paths, then patterns.
@(private)
routes_in_order :: proc(configs: map[string]Compiled_Page, patterns: []string, allocator: mem.Allocator) -> []string {
	routes := make([dynamic]string, 0, len(configs), allocator)
	for route in configs {
		if !slice.contains(patterns, route) {
			append(&routes, route)
		}
	}
	slice.sort(routes[:])
	literals := len(routes)
	append(&routes, ..patterns)
	slice.sort_by(routes[literals:], literal_first)
	return routes[:]
}

// The hook of a page that only a request can answer, or "".
@(private)
request_hook :: proc(page: Compiled_Page) -> string {
	switch {
	case page.authorize != nil:
		return "authorize"
	case page.language != nil:
		return "language"
	case page.starts != nil:
		return "starts"
	}
	return ""
}

// The build file that describes a page, named as its entry: entry-0-0.json
// beside entry-0-0.mjs. The browser reads the params from the address.
@(private)
description_path :: proc(document: Pending_Document, allocator: mem.Allocator) -> string {
	return fmt.aprintf("/%s.json", slashpath.name(document.start), allocator = allocator)
}

// The description of a page, open for the request's params and starts.
@(private)
page_description :: proc(
	document: Pending_Document,
	placeholder, entry: string,
	preload: []string,
	allocator: mem.Allocator,
) -> string {
	out := strings.builder_make(allocator)
	fmt.sbprintf(
		&out,
		`{{"generation":%s,"layout":%s,"frame":%d,"route":%s,"language":%s,"entry":%s,"preload":[`,
		js_literal(placeholder, context.temp_allocator),
		js_literal(document.layout, context.temp_allocator),
		document.frame,
		js_literal(document.pattern, context.temp_allocator),
		js_literal(document.language, context.temp_allocator),
		js_literal(entry, context.temp_allocator),
	)
	for url, i in preload {
		fmt.sbprintf(&out, "%s%s", "," if i > 0 else "", js_literal(url, context.temp_allocator))
	}
	strings.write_string(&out, "]")
	if document.language != LEGACY_LANGUAGE {
		// A legacy page's title is its module's export.
		fmt.sbprintf(&out, `,"title":%s`, js_literal(document.title, context.temp_allocator))
	}
	if document.data != "" {
		fmt.sbprintf(&out, `,"data":%s`, document.data)
	}
	return strings.to_string(out)
}

// Answers a move within a layout. The caller ran the route's authorize and
// language, as for the document. It is never stored: a cache keeps one answer
// for the address, and that is the document.
@(private)
serve_description :: proc(request: ^Request, doc: Compiled_Document, description, vary: string) -> Response {
	out := strings.builder_make(request.allocator)
	strings.write_string(&out, description)
	strings.write_string(&out, `,"params":{`)
	for param, i in request.path_parameters[:request.path_parameter_count] {
		fmt.sbprintf(
			&out,
			"%s%s:%s",
			"," if i > 0 else "",
			js_literal(param.name, request.allocator),
			js_literal(param.value, request.allocator),
		)
	}
	strings.write_string(&out, `},"starts":[`)
	for url, i in page_starts(request, doc) {
		fmt.sbprintf(&out, "%s%s", "," if i > 0 else "", js_literal(url, request.allocator))
	}
	strings.write_string(&out, "]}")
	return core.make_response(
		request,
		.OK,
		{
			{"Content-Type", "application/json; charset=utf-8"},
			{"Cache-Control", "private, no-store" if doc.config.authorize != nil else "no-store"},
			{"Vary", vary},
			assets.NOSNIFF,
		},
		transmute([]u8)strings.to_string(out),
	)
}

// The prefetch rules of a document in a frame: a link that opens in place is
// left out, unless data-saba-reload makes it a document again.
@(private)
layout_speculation_rules :: proc(
	routes: []string,
	failed: map[string]bool,
	pending: []Pending_Document,
	frame: int,
	exclude: []string,
	allocator: mem.Allocator,
) -> string {
	context.allocator = context.temp_allocator
	in_place := make([dynamic]string)
	documents := make([dynamic]string)
	all := make([dynamic]string)
	matches :: proc(routes: []string) -> string {
		terms := make([]string, len(routes))
		for route, i in routes {
			terms[i] = fmt.aprintf(`{{"href_matches":{{"pathname":%s}}}}`, js_literal(route, context.allocator))
		}
		return fmt.aprintf(`{{"or":[%s]}}`, strings.join(terms, ","))
	}
	for route in routes {
		pattern := url_pattern(route)
		same := false
		for document in pending {
			same ||= document.pattern == route && document.layout != "" && document.frame == frame
		}
		if same {
			append(&in_place, pattern)
			append(&all, pattern)
			continue
		}
		if failed[route] {
			continue
		}
		append(&all, pattern)
		if len(in_place) == 0 {
			append(&documents, matches({pattern}))
			continue
		}
		// A route tried earlier answers the paths both match.
		append(&documents, fmt.aprintf(`{{"and":[%s,{{"not":%s}}]}}`, matches({pattern}), matches(in_place[:])))
	}
	append(&documents, fmt.aprintf(`{{"and":[%s,{{"selector_matches":"[data-saba-reload]"}}]}}`, matches(all[:])))
	return fmt.aprintf(
		`{{"prefetch":[{{"source":"document","where":{{"and":[{{"or":[%s]}},{{"not":%s}},{{"not":{{"selector_matches":"[data-saba-no-prefetch]"}}}}]}},"eagerness":"moderate"}}]}}`,
		strings.join(documents[:], ","),
		matches(excluded_patterns(exclude)),
		allocator = allocator,
	)
}

@(private)
layout_rules_path :: proc(frame: int, allocator: mem.Allocator) -> string {
	return fmt.aprintf("/__saba/speculation-rules-%d.json", frame, allocator = allocator)
}
