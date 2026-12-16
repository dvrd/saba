package saba_pages

import "core:log"
import "core:mem"
import "core:path/slashpath"
import "core:strings"
import k "shared:kessel"

// One file of a generation's JavaScript, keyed by its path below the
// generation ("/entry-0-0.mjs").
Bundled_File :: struct {
	key:      string,
	code:     string,
	map_json: string, // to the linked modules, before composition
	// The page entry this file starts, or "".
	entry:    string,
	// Keys of the files it imports statically, and the modules it holds.
	imports:  []string,
	modules:  []string,
}

// Bundles every page's entry at once, so a module two routes share is one
// file that both load. The linker already rewrote each bundled import to its
// key, so any other specifier (an import map name, an external URL or a
// same-origin external) stays as written.
bundle_pages :: proc(
	linked: map[string]string,
	entries: []string,
	minify: bool,
	allocator: mem.Allocator,
) -> (
	files: []Bundled_File,
	ok: bool,
) {
	input := make(map[string]string, context.temp_allocator)
	for key, source in linked {
		if module_script(key) || strings.has_suffix(key, ".json") {
			input[key] = source
		}
	}
	resolve :: proc(specifier, importer: string, user: rawptr) -> (path: string, external: bool, ok: bool) {
		input := (^map[string]string)(user)
		if specifier in input^ {
			return specifier, false, true
		}
		return "", true, true
	}
	g: k.BundleGraph
	defer k.bundle_destroy(&g)
	output, bundled := k.bundle_run(
		&g,
		{
			entries = entries,
			files = input,
			resolve = resolve,
			resolve_user = &input,
			format = .ESM,
			platform = .Browser,
			splitting = true,
			tree_shaking = true,
			minify = minify,
			// Saba's runtime names refs and branch markers explicitly, so no
			// function's name property is read back.
			minify_names = minify,
			source_map = true,
		},
	)
	if !bundled {
		for diagnostic in g.diagnostics {
			if diagnostic.path != "" {
				log.errorf("Cannot bundle pages: /%s:%d:%d: %s", diagnostic.path, diagnostic.line, diagnostic.column, diagnostic.message)
			} else {
				log.errorf("Cannot bundle pages: %s", diagnostic.message)
			}
		}
		return nil, false
	}
	// The output lives in the graph's arena, which ends with this procedure.
	result := make([]Bundled_File, len(output.files), allocator)
	for file, i in output.files {
		imports := make([]string, len(file.imports), allocator)
		for name, j in file.imports {
			imports[j] = strings.concatenate({"/", name}, allocator)
		}
		held := make([]string, len(file.modules), allocator)
		for module, j in file.modules {
			held[j] = strings.clone(module, allocator)
		}
		// A build of one file leaves its name to the caller. Name it as a
		// build of several names its entries.
		name := file.name
		if name == "" {
			name = strings.concatenate({slashpath.name(slashpath.base(file.entry_path)), ".mjs"}, context.temp_allocator)
		}
		result[i] = {
			key      = strings.concatenate({"/", name}, allocator),
			code     = strings.clone(file.code, allocator),
			map_json = strings.clone(file.map_json, allocator),
			entry    = strings.clone(file.entry_path, allocator),
			imports  = imports,
			modules  = held,
		}
	}
	return result, true
}
