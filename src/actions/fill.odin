package saba_actions

import core "../core"
import "core:mem"
import "core:net"
import "core:strings"

// The page a native form was sent from, as the application serves it to the
// caller: the built document for path, uncompressed, or false when request
// may not see it. Saba sets this for its actions. It is called on the
// connection's owner and must not block.
Page_Renderer :: struct {
	data:   rawptr,
	render: proc(data: rawptr, request: ^core.Request, path: string, allocator: mem.Allocator) -> ([]u8, bool),
}

// Writes a refused native submission back into the page: the first form of
// the action gets the submitted values, and its error slots the messages.
// The page is shown from the action's address, so the form's action names
// the page it came from (from), where success goes back to.
// Passwords and files are never written back. The document is Saba's own
// build, so its tags are well formed with quoted attributes.
fill_page :: proc(document, action_name, from, body: string, refused: Rejected, allocator: mem.Allocator) -> (string, bool) {
	marker := strings.concatenate({` data-saba-form="`, action_name, `"`}, context.temp_allocator)
	at := strings.index(document, marker)
	if at < 0 {
		return "", false
	}
	start := strings.last_index(document[:at], "<form")
	end_offset := strings.index(document[at:], "</form>")
	if start < 0 || end_offset < 0 {
		return "", false
	}
	end := at + end_offset
	fields, readable := form_fields(body, context.temp_allocator)
	if !readable {
		fields = nil
	}
	slots := make(map[string]bool, context.temp_allocator)
	scan := document[start:end]
	for {
		slot := strings.index(scan, ` data-saba-error="`)
		if slot < 0 {
			break
		}
		scan = scan[slot:]
		tag_end := strings.index_byte(scan, '>')
		if tag_end < 0 {
			break
		}
		slots[attribute(scan[:tag_end], "data-saba-error")] = true
		scan = scan[tag_end:]
	}
	used := make(map[string]int, context.temp_allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, document[:start])
	rest := document[start:end]
	if open_end := strings.index_byte(rest, '>'); open_end >= 0 && from != "" {
		open := without_attribute(rest[:open_end], "action")
		strings.write_string(&b, open)
		strings.write_string(&b, ` action="`)
		write_html_text(&b, strings.concatenate({ACTIONS_PATH, action_name, "?from=", net.percent_encode(from, context.temp_allocator)}, context.temp_allocator))
		strings.write_string(&b, `">`)
		rest = rest[open_end + 1:]
	}
	for len(rest) > 0 {
		open := strings.index_byte(rest, '<')
		if open < 0 {
			strings.write_string(&b, rest)
			break
		}
		strings.write_string(&b, rest[:open])
		rest = rest[open:]
		close := strings.index_byte(rest, '>')
		if close < 0 {
			strings.write_string(&b, rest)
			break
		}
		tag := rest[:close + 1]
		rest = rest[close + 1:]
		switch {
		case strings.has_prefix(tag, "<input "):
			fill_input(&b, tag, fields, &used, refused)
		case strings.has_prefix(tag, "<output ") && strings.contains(tag, ` data-saba-error="`):
			strings.write_string(&b, tag)
			if message := slot_message(refused, attribute(tag, "data-saba-error"), slots); message != "" {
				write_html_text(&b, message)
			}
		case:
			strings.write_string(&b, tag)
		}
	}
	strings.write_string(&b, document[end:])
	return strings.to_string(b), true
}

@(private)
fill_input :: proc(b: ^strings.Builder, tag: string, fields: []Form_Field, used: ^map[string]int, refused: Rejected) {
	name := attribute(tag, "name")
	kind := strings.to_lower(attribute(tag, "type"), context.temp_allocator)
	if name == "" {
		strings.write_string(b, tag)
		return
	}
	invalid := false
	for e in refused.fields {
		invalid ||= e.field == name
	}
	body := tag[:len(tag) - 1]
	if strings.has_suffix(body, "/") {
		body = body[:len(body) - 1]
	}
	switch kind {
	case "password", "file", "hidden", "submit", "button", "reset", "image":
		strings.write_string(b, body)
	case "checkbox", "radio":
		own := attribute(tag, "value")
		if !strings.contains(tag, ` value="`) {
			own = "on"
		}
		strings.write_string(b, without_attribute(body, "checked"))
		for field in fields {
			if field.name == name && field.value == own {
				strings.write_string(b, ` checked=""`)
				break
			}
		}
	case:
		// Repeated names take their values in order.
		index := used[name]
		value := ""
		seen := 0
		for field in fields {
			if field.name != name {
				continue
			}
			if seen == index {
				value = field.value
				break
			}
			seen += 1
		}
		used[name] = index + 1
		strings.write_string(b, without_attribute(body, "value"))
		strings.write_string(b, ` value="`)
		write_html_text(b, value)
		strings.write_byte(b, '"')
	}
	if invalid {
		strings.write_string(b, ` aria-invalid="true"`)
	}
	strings.write_byte(b, '>')
}

// A field's slot shows its message. The form's own slot (an empty name) shows
// the rejection's message, then the messages of fields without a slot; a
// rejection with neither gets the sentence saba/http's messageFor gives.
slot_message :: proc(refused: Rejected, name: string, slots: map[string]bool) -> string {
	if name != "" {
		for e in refused.fields {
			if e.field == name {
				return e.message
			}
		}
		return ""
	}
	if len(refused.fields) == 0 {
		switch {
		case refused.message != "":
			return refused.message
		case refused.status == .Too_Many_Requests:
			return "Too many attempts. Wait a minute, then try again."
		}
		return "We couldn’t complete that right now. Please try again."
	}
	parts := make([dynamic]string, context.temp_allocator)
	if refused.message != "" {
		append(&parts, refused.message)
	}
	for e in refused.fields {
		if e.field == "" || !slots[e.field] {
			append(&parts, e.message)
		}
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

// The decoded value of a quoted attribute, or "" when the tag has none.
@(private)
attribute :: proc(tag, name: string) -> string {
	needle := strings.concatenate({" ", name, `="`}, context.temp_allocator)
	at := strings.index(tag, needle)
	if at < 0 {
		return ""
	}
	value := tag[at + len(needle):]
	value = value[:max(strings.index_byte(value, '"'), 0)]
	for pair in ([][2]string{{"&quot;", `"`}, {"&lt;", "<"}, {"&gt;", ">"}, {"&#13;", "\r"}, {"&amp;", "&"}}) {
		value, _ = strings.replace_all(value, pair[0], pair[1], context.temp_allocator)
	}
	return value
}

@(private)
without_attribute :: proc(tag, name: string) -> string {
	needle := strings.concatenate({" ", name, `="`}, context.temp_allocator)
	at := strings.index(tag, needle)
	if at < 0 {
		return tag
	}
	close := strings.index_byte(tag[at + len(needle):], '"')
	if close < 0 {
		return tag
	}
	return strings.concatenate({tag[:at], tag[at + len(needle) + close + 1:]}, context.temp_allocator)
}

@(private)
write_html_text :: proc(b: ^strings.Builder, text: string) {
	for c in text {
		switch c {
		case '&':
			strings.write_string(b, "&amp;")
		case '<':
			strings.write_string(b, "&lt;")
		case '>':
			strings.write_string(b, "&gt;")
		case '"':
			strings.write_string(b, "&quot;")
		case '\r':
			strings.write_string(b, "&#13;")
		case:
			strings.write_rune(b, c)
		}
	}
}
