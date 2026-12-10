package saba_modules

import jsx "../jsx"
import "core:encoding/json"
import "core:mem"
import "core:path/slashpath"

// A source map document for a module compiled from source, as development
// serves beside a module. module_name and source_name are bare names relative
// to the map's own URL, so no filesystem path reaches the browser. The source
// is embedded. With no JSX mappings the module is the source, line for line.
source_map_document :: proc(
	compiled: jsx.Source_Map,
	source, module_name, source_name: string,
	allocator: mem.Allocator,
) -> (
	document: string,
	ok: bool,
) {
	mappings := compiled.mappings
	if compiled.version == 0 {
		mappings = identity_mappings(source, allocator)
	}
	body, error := json.marshal(
		Source_Map_Document {
			version = 3,
			file = slashpath.base(module_name),
			sources = {slashpath.base(source_name)},
			sources_content = {source},
			names = {},
			mappings = mappings,
		},
		allocator = allocator,
	)
	if error != nil {
		return "", false
	}
	return string(body), true
}
