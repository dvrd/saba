package saba_pages

import "core:encoding/json"
import "core:mem"
import "core:path/slashpath"
import "core:slice"
import "core:strings"

// One mapping of a generated line. source is -1 for a column that maps to
// nothing, such as code the bundler wrote itself.
Map_Segment :: struct {
	column, source, line, original_column: int,
}

// A version 3 source map with its mappings decoded, one slice per generated
// line, each sorted by column.
Decoded_Map :: struct {
	sources:  []string,
	contents: []string,
	lines:    [][]Map_Segment,
}

@(private = "file")
Map_Document :: struct {
	version:         int,
	file:            string,
	sources:         []string,
	sources_content: []string `json:"sourcesContent"`,
	names:           []string,
	mappings:        string,
}

@(private = "file")
Map_Json :: struct {
	version:         int,
	sources:         []string,
	sources_content: []string `json:"sourcesContent"`,
	mappings:        string,
}

@(private = "file")
BASE64_DIGITS :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

decode_source_map :: proc(text: string, allocator: mem.Allocator) -> (decoded: Decoded_Map, ok: bool) {
	document: Map_Json
	if json.unmarshal_string(text, &document, allocator = allocator) != nil || document.version != 3 {
		return
	}
	decoded.sources = document.sources
	decoded.contents = make([]string, len(document.sources), allocator)
	copy(decoded.contents, document.sources_content)
	lines := make([dynamic][]Map_Segment, allocator)
	line := make([dynamic]Map_Segment, allocator)
	source, original_line, original_column := 0, 0, 0
	column := 0
	fields: [5]int
	count := 0
	value, shift := 0, uint(0)
	finish_segment :: proc(
		line: ^[dynamic]Map_Segment,
		fields: [5]int,
		count: int,
		column, source, original_line, original_column: ^int,
		sources: int,
	) -> bool {
		switch count {
		case 0:
			return true
		case 1:
			column^ += fields[0]
			append(line, Map_Segment{column = column^, source = -1})
		case 4, 5:
			column^ += fields[0]
			source^ += fields[1]
			original_line^ += fields[2]
			original_column^ += fields[3]
			if source^ < 0 || source^ >= sources || original_line^ < 0 || original_column^ < 0 {
				return false
			}
			append(line, Map_Segment{column^, source^, original_line^, original_column^})
		case:
			return false
		}
		return column^ >= 0
	}
	for c in transmute([]u8)document.mappings {
		switch c {
		case ',', ';':
			if shift != 0 ||
			   !finish_segment(&line, fields, count, &column, &source, &original_line, &original_column, len(document.sources)) {
				return
			}
			count = 0
			if c == ';' {
				slice.sort_by(line[:], proc(a, b: Map_Segment) -> bool {return a.column < b.column})
				append(&lines, line[:])
				line = make([dynamic]Map_Segment, allocator)
				column = 0
			}
		case:
			digit := strings.index_byte(BASE64_DIGITS, c)
			if digit < 0 || count == len(fields) || shift > 30 {
				return
			}
			value |= (digit & 31) << shift
			if digit & 32 != 0 {
				shift += 5
				continue
			}
			fields[count] = -(value >> 1) if value & 1 != 0 else value >> 1
			count += 1
			value, shift = 0, 0
		}
	}
	if shift != 0 ||
	   !finish_segment(&line, fields, count, &column, &source, &original_line, &original_column, len(document.sources)) {
		return
	}
	slice.sort_by(line[:], proc(a, b: Map_Segment) -> bool {return a.column < b.column})
	append(&lines, line[:])
	decoded.lines = lines[:]
	return decoded, true
}

// The mapping in effect at a zero-based generated position: the last segment
// of the line at or before the column.
original_position :: proc(decoded: Decoded_Map, line, column: int) -> (segment: Map_Segment, ok: bool) {
	if line < 0 || line >= len(decoded.lines) {
		return
	}
	segments := decoded.lines[line]
	low, high := 0, len(segments)
	for low < high {
		middle := (low + high) / 2
		if segments[middle].column <= column {
			low = middle + 1
		} else {
			high = middle
		}
	}
	if low == 0 || segments[low - 1].source < 0 {
		return
	}
	return segments[low - 1], true
}

@(private = "file")
write_vlq :: proc(b: ^strings.Builder, value: int) {
	rest := value << 1 if value >= 0 else ((-value) << 1) | 1
	for {
		digit := rest & 31
		rest >>= 5
		if rest > 0 {
			digit |= 32
		}
		digits := BASE64_DIGITS
		strings.write_byte(b, digits[digit])
		if rest == 0 {
			return
		}
	}
}

encode_source_map :: proc(decoded: Decoded_Map, file: string, allocator: mem.Allocator) -> (string, bool) {
	b := strings.builder_make(allocator)
	source, original_line, original_column := 0, 0, 0
	for segments, index in decoded.lines {
		if index != 0 {
			strings.write_byte(&b, ';')
		}
		column := 0
		for segment, n in segments {
			if n != 0 {
				strings.write_byte(&b, ',')
			}
			write_vlq(&b, segment.column - column)
			column = segment.column
			if segment.source < 0 {
				continue
			}
			write_vlq(&b, segment.source - source)
			write_vlq(&b, segment.line - original_line)
			write_vlq(&b, segment.original_column - original_column)
			source, original_line, original_column = segment.source, segment.line, segment.original_column
		}
	}
	body, error := json.marshal(
		Map_Document {
			version = 3,
			file = file,
			sources = decoded.sources,
			sources_content = decoded.contents,
			names = {},
			mappings = strings.to_string(b),
		},
		allocator = allocator,
	)
	return string(body), error == nil
}

// Carries a bundle's map through to the sources its modules were compiled
// from. inputs holds, by module key ("/ui/page.js"), the map of that module's
// compilation, whose sources are named relative to the module. The bundle
// names a module by its key without the leading slash. A module without an
// input map is its own source.
compose_source_maps :: proc(
	bundle: string,
	file: string,
	inputs: map[string]Decoded_Map,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	outer, ok := decode_source_map(bundle, allocator)
	if !ok {
		return "", false
	}
	sources := make([dynamic]string, allocator)
	contents := make([dynamic]string, allocator)
	index_of := make(map[string]int, allocator = context.temp_allocator)
	add :: proc(sources, contents: ^[dynamic]string, index_of: ^map[string]int, name, content: string) -> int {
		if index, found := index_of[name]; found {
			return index
		}
		index_of[name] = len(sources)
		append(sources, name)
		append(contents, content)
		return len(sources) - 1
	}
	// For each outer source: its input map, and where each input source went.
	input_of := make([]^Decoded_Map, len(outer.sources), context.temp_allocator)
	renamed := make([][]int, len(outer.sources), context.temp_allocator)
	for name, i in outer.sources {
		key := strings.concatenate({"/", name}, context.temp_allocator)
		if input, found := &inputs[key]; found {
			input_of[i] = input
			renamed[i] = make([]int, len(input.sources), context.temp_allocator)
			for inner, j in input.sources {
				renamed[i][j] = add(
					&sources,
					&contents,
					&index_of,
					slashpath.join({slashpath.dir(name, context.temp_allocator), inner}, allocator),
					input.contents[j],
				)
			}
		} else {
			renamed[i] = make([]int, 1, context.temp_allocator)
			renamed[i][0] = add(&sources, &contents, &index_of, name, outer.contents[i])
		}
	}
	lines := make([][]Map_Segment, len(outer.lines), allocator)
	for segments, n in outer.lines {
		mapped := make([dynamic]Map_Segment, 0, len(segments), allocator)
		for segment in segments {
			if segment.source < 0 {
				append(&mapped, segment)
				continue
			}
			input := input_of[segment.source]
			if input == nil {
				append(&mapped, Map_Segment{segment.column, renamed[segment.source][0], segment.line, segment.original_column})
				continue
			}
			original, found := original_position(input^, segment.line, segment.original_column)
			if !found {
				// Code the compiler wrote has no source of its own.
				append(&mapped, Map_Segment{column = segment.column, source = -1})
				continue
			}
			append(&mapped, Map_Segment{segment.column, renamed[segment.source][original.source], original.line, original.original_column})
		}
		lines[n] = mapped[:]
	}
	return encode_source_map({sources = sources[:], contents = contents[:], lines = lines}, file, allocator)
}
