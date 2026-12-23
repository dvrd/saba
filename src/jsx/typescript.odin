package saba_jsx

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import k "shared:kessel"

Source_Language :: enum {
	JavaScript,
	TypeScript,
}

// .ts and .tsx sources are TypeScript; the suffix is compared without regard
// to case, as assets.source_suffix compares it.
source_language :: proc(file: string) -> Source_Language {
	for suffix in ([]string{".ts", ".tsx"}) {
		if len(file) >= len(suffix) && strings.equal_fold(file[len(file) - len(suffix):], suffix) {
			return .TypeScript
		}
	}
	return .JavaScript
}

// Kessel strips the types and keeps the JSX; the JavaScript compiler then runs
// on that text, and every position it reports is carried back into the
// TypeScript source through Kessel's offsets.
@(private)
compile_typescript_module :: proc(
	source, file: string,
	template: bool,
	allocator: mem.Allocator,
	warnings: ^[dynamic]JSX_Error,
	source_map: ^Source_Map,
	layout: bool,
) -> (
	Page_Template,
	JSX_Error,
) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return {}, {file, 1, 1, "Could not allocate memory for the TypeScript compiler"}
	}
	defer virtual.arena_destroy(&scratch)
	work := virtual.arena_allocator(&scratch)

	stripped, records, failure := strip_types(source, file, work, allocator)
	if failure.message != "" {
		return {}, failure
	}
	staged: [dynamic]JSX_Error
	staged.allocator = work
	inner_map: Source_Map
	page, err := compile_javascript_module(
		stripped,
		file,
		template,
		allocator,
		&staged if warnings != nil else nil,
		&inner_map if source_map != nil else nil,
		layout,
	)
	shift := Typed_Positions{stripped, source, records}
	if err.message != "" {
		return {}, typed_diagnostic(shift, err)
	}
	for warning in staged {
		if warnings.allocator.procedure == nil {
			warnings.allocator = allocator
		}
		append(warnings, typed_diagnostic(shift, warning))
	}
	if source_map != nil {
		for &entry in inner_map.entries {
			start := typed_offset(shift, entry.source_start)
			end := max(start, typed_offset(shift, entry.source_end))
			entry.original_line, entry.original_column = utf16_position(source, start)
			entry.source_start, entry.source_end = start, end
		}
		delete(inner_map.mappings, allocator)
		inner_map.mappings = encode_mappings(inner_map.entries, allocator)
		source_map^ = inner_map
	}
	return page, {}
}

// Strips TypeScript syntax and keeps JSX as written. records map offsets in
// the result to offsets in source, in the order of the result. A failure's
// message outlives the work allocator.
@(private)
strip_types :: proc(
	source, file: string,
	allocator: mem.Allocator,
	message_allocator: mem.Allocator,
) -> (
	javascript: string,
	records: []k.SourceMapRecord,
	failure: JSX_Error,
) {
	context.allocator = allocator
	job: k.ParseJob
	config := k.ParseConfig {
		lang_override        = k.Lang.TSX if strings.equal_fold(file[max(0, len(file) - 4):], ".tsx") else k.Lang.TS,
		source_type_override = k.SourceType.Module,
		preserve_parens      = true,
	}
	if !k.parse_job_open_inline(&job, source, config, file) {
		return "", nil, {file, 1, 1, "Could not initialize the TypeScript parser"}
	}
	defer k.parse_job_close(&job)
	k.parse_job_run(&job)
	if len(job.parser.errors) != 0 {
		err := job.parser.errors[0]
		at := int(err.start)
		// Kessel reports a closing-tag mismatch at the following token, as
		// compile_javascript_module also corrects.
		if strings.has_prefix(err.message, "Expected corresponding JSX closing tag") {
			if closing := strings.last_index(source[:min(len(source), at)], "</"); closing >= 0 {
				at = closing
			}
		}
		line, column := rune_position(source, at)
		return "", nil, {file, line, column, strings.clone(err.message, message_allocator)}
	}
	// Both compile to CommonJS (require, module.exports), which a browser
	// module cannot run. An alias of a qualified name (import x = A.B) is not
	// CommonJS and compiles.
	for statement in job.program.body {
		refused: string
		at: u32
		if alias, is_alias := statement^.(^k.TSImportEqualsDeclaration); is_alias {
			if _, required := alias.module_reference.(^k.TSExternalModuleReference); required {
				refused, at = "TypeScript 'import x = require()' is not supported in a browser module", alias.loc.start
			}
		} else if assignment, is_assignment := statement^.(^k.TSExportAssignment); is_assignment {
			refused, at = "TypeScript 'export =' is not supported in a browser module", assignment.loc.start
		}
		if refused != "" {
			line, column := rune_position(source, int(at))
			return "", nil, {file, line, column, refused}
		}
	}
	cg: k.Codegen
	sm: k.SourceMap
	diagnostic := k.transform_generate(&job, &cg, k.TransformOptions{jsx = "preserve"}, &sm)
	if failed, bad := diagnostic.?; bad {
		line, column := rune_position(source, int(failed.loc.start))
		return "", nil, {file, line, column, strings.clone(failed.what, message_allocator)}
	}
	javascript = strings.clone(string(cg.buf[:cg.pos]), allocator)
	records = slice.clone(sm.records[:], allocator)
	slice.sort_by(records, proc(a, b: k.SourceMapRecord) -> bool {return a.gen_offset < b.gen_offset})
	return javascript, records, {}
}

@(private)
Typed_Positions :: struct {
	stripped, source: string,
	records:          []k.SourceMapRecord,
}

// The offset in the TypeScript source of an offset in the stripped text.
// Kessel records where each token it prints came from. A position between
// two records is carried from the nearer one only across text that is the
// same in both files; otherwise it lands on the next token's source, so a
// line that began with whitespace still points at its own first token.
@(private)
typed_offset :: proc(t: Typed_Positions, at: int) -> int {
	if len(t.records) == 0 {
		return min(at, len(t.source))
	}
	next, _ := slice.binary_search_by(t.records, u32(at), proc(r: k.SourceMapRecord, at: u32) -> slice.Ordering {
		return slice.cmp(r.gen_offset, at)
	})
	if next < len(t.records) && int(t.records[next].gen_offset) == at {
		return int(t.records[next].src_offset)
	}
	if next < len(t.records) {
		after := t.records[next]
		gap := t.stripped[at:after.gen_offset]
		src := int(after.src_offset)
		if len(gap) <= src && t.source[src - len(gap):src] == gap {
			return src - len(gap)
		}
		if strings.trim_space(gap) == "" {
			return src
		}
	}
	if next == len(t.records) {
		// Past the last record, the end of both files is the same text.
		tail := t.stripped[at:]
		if len(tail) <= len(t.source) && strings.has_suffix(t.source, tail) {
			return len(t.source) - len(tail)
		}
	}
	if next > 0 {
		before := t.records[next - 1]
		copied := t.stripped[before.gen_offset:at]
		src := int(before.src_offset)
		if src + len(copied) <= len(t.source) && t.source[src:src + len(copied)] == copied {
			return src + len(copied)
		}
		return src
	}
	return 0
}

@(private)
typed_diagnostic :: proc(t: Typed_Positions, err: JSX_Error) -> JSX_Error {
	at := rune_offset(t.stripped, err.line, err.column)
	moved := err
	moved.line, moved.column = rune_position(t.source, typed_offset(t, at))
	return moved
}

// 1-based line and column in code points, as jsx_diagnostic reports them.
@(private)
rune_position :: proc(text: string, at: int) -> (line, column: int) {
	line, column = 1, 1
	for r in text[:clamp(at, 0, len(text))] {
		if r == '\n' {
			line += 1
			column = 1
		} else {
			column += 1
		}
	}
	return
}

@(private)
rune_offset :: proc(text: string, line, column: int) -> int {
	l, c := 1, 1
	for r, i in text {
		if l == line && c == column {
			return i
		}
		if r == '\n' {
			if l == line {
				return i
			}
			l += 1
			c = 1
		} else {
			c += 1
		}
	}
	return len(text)
}

// 0-based line and UTF-16 column, as note_position counts them.
@(private)
utf16_position :: proc(text: string, at: int) -> (line, column: int) {
	for i in 0 ..< clamp(at, 0, len(text)) {
		c := text[i]
		if c == '\n' {
			line += 1
			column = 0
		} else if c < 0x80 || c >= 0xc0 {
			column += 2 if c >= 0xf0 else 1
		}
	}
	return
}
