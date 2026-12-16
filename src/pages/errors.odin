package saba_pages

import core "../core"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

// A compiled page sends its uncaught errors and unhandled rejections here.
ERROR_REPORT_PATH :: "/__saba/errors"
ERROR_REPORT_MAX_BYTES :: 16 * 1024
// Reports accepted per second across the process; the rest are dropped, so a
// broken release or a hostile client cannot flood the log.
ERROR_REPORTS_PER_SECOND :: 20

// What a browser reported, with the stack read back to the sources.
Client_Error :: struct {
	generation, route, page: string,
	kind:                    string, // "error" or "rejection"
	message:                 string,
	// Each frame in this generation's files names the source the application
	// wrote, its line and column. Other frames stay as the browser wrote them.
	stack:                   string,
	// The report named the generation being served, whose maps the server holds.
	symbolized:              bool,
	user_agent:              string,
}

// Compiled pages report their errors to the server unless disabled is set.
// Without on_report a report is logged as an error. Text in a report comes
// from the browser: treat it as untrusted.
Client_Error_Reports :: struct {
	disabled:  bool,
	on_report: proc(data: rawptr, report: ^Client_Error),
	data:      rawptr,
}

@(private = "file")
Report_Window :: struct {
	mu:      sync.Mutex,
	second:  i64,
	count:   int,
	dropped: int,
}

@(private = "file")
report_window: Report_Window

@(private = "file")
report_admitted :: proc() -> (admitted: bool, dropped: int) {
	now := time.time_to_unix(time.now())
	sync.guard(&report_window.mu)
	if report_window.second != now {
		dropped = report_window.dropped
		report_window.second, report_window.count, report_window.dropped = now, 0, 0
	}
	if report_window.count >= ERROR_REPORTS_PER_SECOND {
		report_window.dropped += 1
		return false, dropped
	}
	report_window.count += 1
	return true, dropped
}

@(private = "file")
Report_Body :: struct {
	generation, route, page, kind, message, stack: string,
}

// Answers POST /__saba/errors for an application with compiled pages.
serve_error_report :: proc(request: ^Request, cache: Page_Cache) -> Response {
	reports := cache.build.client_errors
	if reports.disabled || len(cache.build.documents) == 0 {
		return core.not_found(request)
	}
	if len(request.body) > ERROR_REPORT_MAX_BYTES {
		return core.make_response(request, .Content_Too_Large)
	}
	body: Report_Body
	if json.unmarshal(request.body, &body, allocator = request.allocator) != nil {
		return core.make_response(request, .Bad_Request)
	}
	admitted, dropped := report_admitted()
	if dropped > 0 {
		log.warnf("Dropped %d browser error reports over the limit of %d a second", dropped, ERROR_REPORTS_PER_SECOND)
	}
	if !admitted {
		return core.make_response(request, .No_Content)
	}
	report := Client_Error {
		generation = plain_text(body.generation, 64, false, request.allocator),
		route      = plain_text(body.route, 512, false, request.allocator),
		page       = plain_text(body.page, 2048, false, request.allocator),
		kind       = "rejection" if body.kind == "rejection" else "error",
		message    = plain_text(body.message, 2048, false, request.allocator),
		user_agent = plain_text(core.header_value(request, "User-Agent"), 512, false, request.allocator),
	}
	stack := plain_text(body.stack, 8192, true, request.allocator)
	if report.generation == cache.build.id {
		report.stack, report.symbolized = symbolize_stack(stack, cache.build, request.allocator)
	} else {
		report.stack = stack
	}
	if reports.on_report != nil {
		reports.on_report(reports.data, &report)
	} else {
		log.errorf(
			"Browser %s on %s (route %s, generation %s%s): %s\n%s",
			report.kind,
			report.page,
			report.route,
			report.generation,
			"" if report.symbolized else ", not symbolized",
			report.message,
			report.stack,
		)
	}
	return core.make_response(request, .No_Content)
}

// At most limit bytes of text, cut at a character boundary, without control
// characters except newlines where they are kept, so a report cannot forge
// log lines.
@(private = "file")
plain_text :: proc(text: string, limit: int, newlines: bool, allocator: mem.Allocator) -> string {
	b := strings.builder_make(0, min(len(text), limit), allocator)
	for r in text {
		width := utf8.rune_size(r)
		if strings.builder_len(b) + width > limit {
			break
		}
		switch {
		case r == '\n' && newlines:
			strings.write_rune(&b, r)
		case r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || r == 0x2028 || r == 0x2029:
			strings.write_byte(&b, ' ')
		case:
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// Rewrites each "<url>/__saba/build/<id>/<file>:<line>:<column>" whose file
// has a kept map to "<source>:<line>:<column>", lines and columns one-based
// as browsers write them. A frame the map does not cover stays as written.
symbolize_stack :: proc(stack: string, build: Build_Cache, allocator: mem.Allocator) -> (string, bool) {
	marker := fmt.tprintf("%s%s/", BUILD_PATH, build.id)
	decoded := make(map[string]Decoded_Map, allocator = context.temp_allocator)
	out := strings.builder_make(allocator)
	rest := stack
	for {
		at := strings.index(rest, marker)
		if at < 0 {
			strings.write_string(&out, rest)
			break
		}
		// The URL starts after the last separator before the marker.
		start := at
		for start > 0 && !strings.contains_rune(" \t\n(@", rune(rest[start - 1])) {
			start -= 1
		}
		name_end := at + len(marker)
		for name_end < len(rest) && rest[name_end] != ':' && !strings.contains_rune(" \t\n)", rune(rest[name_end])) {
			name_end += 1
		}
		line, column, end, numbered := frame_position(rest, name_end)
		key := strings.concatenate({BUILD_PATH, build.id, "/", rest[at + len(marker):name_end]}, context.temp_allocator)
		replaced := false
		if numbered {
			if document, kept := build.source_maps[key]; kept {
				source_map, ready := decoded[key]
				if !ready {
					source_map, ready = decode_source_map(document, context.temp_allocator)
					if ready {
						decoded[key] = source_map
					}
				}
				if ready {
					if original, found := original_position(source_map, line - 1, column - 1); found {
						strings.write_string(&out, rest[:start])
						fmt.sbprintf(&out, "%s:%d:%d", source_map.sources[original.source], original.line + 1, original.original_column + 1)
						replaced = true
					}
				}
			}
		}
		if !replaced {
			end = name_end
			strings.write_string(&out, rest[:end])
		}
		rest = rest[end:]
	}
	return strings.to_string(out), true
}

// Reads ":<line>:<column>" at offset.
@(private = "file")
frame_position :: proc(text: string, offset: int) -> (line, column, end: int, ok: bool) {
	number :: proc(text: string, at: int) -> (value, end: int, ok: bool) {
		if at >= len(text) || text[at] != ':' {
			return
		}
		end = at + 1
		for end < len(text) && text[end] >= '0' && text[end] <= '9' && end - at <= 9 {
			end += 1
		}
		value, ok = strconv.parse_int(text[at + 1:end], 10)
		return value, end, ok && value > 0
	}
	line, end, ok = number(text, offset)
	if !ok {
		return
	}
	column, end, ok = number(text, end)
	return
}
