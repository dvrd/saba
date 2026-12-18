package saba_actions

import "base:runtime"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strings"

// The types an action may take and answer are those with one plain JSON and
// form-field shape: strings, booleans, numbers, enums (by name), Maybe(T),
// arrays and slices, and structs of those. A failure names the action and the
// path to the type it refuses.
check_actions :: proc(list: []Action) -> (reason: string, ok: bool) {
	names := make(map[string]typeid, context.temp_allocator)
	actions := make(map[string]bool, context.temp_allocator)
	for action in list {
		if !javascript_identifier(action.name) {
			return fmt.tprintf("Action name %q is not a JavaScript identifier", action.name), false
		}
		if action.name in actions {
			return fmt.tprintf("Action %q is declared twice", action.name), false
		}
		actions[action.name] = true
		if action.run == nil || action.invoke == nil {
			return fmt.tprintf("Action %q has no procedure; make it with actions.action", action.name), false
		}
		for side in ([]struct {
				id:    typeid,
				label: string,
			}{{action.input, "input"}, {action.output, "output"}}) {
			if _, is_struct := reflect.type_info_base(type_info_of(side.id)).variant.(^runtime.Type_Info_Struct); !is_struct {
				return fmt.tprintf("Action %q: its %s must be a struct", action.name, side.label), false
			}
			if why, accepted := check_type(type_info_of(side.id), side.label, &names); !accepted {
				return fmt.tprintf("Action %q: %s", action.name, why), false
			}
		}
	}
	return "", true
}

@(private)
check_type :: proc(info: ^runtime.Type_Info, path: string, names: ^map[string]typeid) -> (reason: string, ok: bool) {
	if named, is_named := info.variant.(^runtime.Type_Info_Named); is_named {
		if _, is_struct := reflect.type_info_base(info).variant.(^runtime.Type_Info_Struct); is_struct {
			if seen, present := names[named.name]; present && seen != info.id {
				return fmt.tprintf("%s: two different types are named %s", path, named.name), false
			}
			if seen, present := names[named.name]; present && seen == info.id {
				return "", true
			}
			names[named.name] = info.id
		}
	}
	base := reflect.type_info_base(info)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if v.is_cstring {
			return fmt.tprintf("%s is a cstring; use string", path), false
		}
		return "", true
	case ^runtime.Type_Info_Boolean, ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float:
		return "", true
	case ^runtime.Type_Info_Enum:
		return "", true
	case ^runtime.Type_Info_Union:
		if len(v.variants) != 1 {
			return fmt.tprintf("%s is a union; only Maybe(T) is accepted", path), false
		}
		return check_type(v.variants[0], path, names)
	case ^runtime.Type_Info_Slice:
		return check_type(v.elem, fmt.tprintf("%s[]", path), names)
	case ^runtime.Type_Info_Dynamic_Array:
		return check_type(v.elem, fmt.tprintf("%s[]", path), names)
	case ^runtime.Type_Info_Array:
		return check_type(v.elem, fmt.tprintf("%s[]", path), names)
	case ^runtime.Type_Info_Struct:
		if .raw_union in v.flags {
			return fmt.tprintf("%s is a raw union", path), false
		}
		// The TypeScript interface takes the struct's name.
		if _, is_named := info.variant.(^runtime.Type_Info_Named); !is_named {
			return fmt.tprintf("%s is an anonymous struct; give it a name", path), false
		}
		for i in 0 ..< int(v.field_count) {
			name, skip := field_name(v, i)
			if skip {
				continue
			}
			if .Using in v.field_flags[i] {
				return fmt.tprintf("%s.%s is a using field; name its fields instead", path, v.names[i]), false
			}
			check_type(v.types[i], fmt.tprintf("%s.%s", path, name), names) or_return
		}
		return "", true
	}
	return fmt.tprintf("%s has type %v, which has no form-field shape", path, info.id), false
}

// The JSON key of a struct field, as core:encoding/json reads and writes it.
field_name :: proc(s: ^runtime.Type_Info_Struct, i: int) -> (name: string, skip: bool) {
	name, _ = json_tag(reflect.struct_tag_get(reflect.Struct_Tag(s.tags[i]), "json"))
	if name == "-" || (name == "" && s.names[i] == "_") {
		return "", true
	}
	if name == "" {
		name = s.names[i]
	}
	return name, false
}

// The name and options of a json tag, split as core:encoding/json splits them
// (its json_name_from_tag_value is private).
@(private)
json_tag :: proc(value: string) -> (name, extra: string) {
	name = value
	if comma := strings.index_byte(name, ','); comma >= 0 {
		name, extra = value[:comma], value[comma + 1:]
	}
	return
}

@(private)
omitted_when_empty :: proc(s: ^runtime.Type_Info_Struct, i: int) -> bool {
	_, extra := json_tag(reflect.struct_tag_get(reflect.Struct_Tag(s.tags[i]), "json"))
	return strings.contains(extra, "omitempty")
}

@(private)
javascript_identifier :: proc(name: string) -> bool {
	if name == "" {
		return false
	}
	for c, i in transmute([]u8)name {
		letter := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$'
		if !letter && (i == 0 || c < '0' || c > '9') {
			return false
		}
	}
	switch name {
	case "default", "class", "function", "return", "new", "delete", "import", "export", "this", "super":
		return false
	}
	return true
}

// The module a page imports as "saba/actions": one function per action.
client_module :: proc(list: []Action, http_url: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Generated by Saba from the application's actions.\n")
	fmt.sbprintf(&b, "import {{ action }} from %s;\n", json_string(http_url, context.temp_allocator))
	for a in list {
		fmt.sbprintf(&b, "export const %s = action(%s);\n", a.name, json_string(a.name, context.temp_allocator))
	}
	return strings.to_string(b)
}

// What an action call returns, as saba/http's send() builds it.
ACTION_TYPES :: `  export type Result<T> =
    | { status: "ok"; httpStatus: number; data: T }
    | { status: "rejected"; httpStatus: number; code?: string; message?: string;
        fields?: Record<string, string>; data: unknown }
    | { status: "offline" }
    | { status: "timeout"; timeoutMs: number }
    | { status: "cancelled"; reason: unknown }
    | { status: "unreadable"; httpStatus: number };
  export interface Action<I, O> {
    (input: I, options?: { signal?: AbortSignal; timeoutMs?: number }): Promise<Result<O>>;
    readonly url: string;
    readonly actionName: string;
  }
`

// TypeScript declarations for "saba/actions", for editors and tsc.
declarations :: proc(list: []Action, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Generated by Saba from the application's actions. Do not edit.\n")
	strings.write_string(&b, "declare module \"saba/actions\" {\n")
	strings.write_string(&b, ACTION_TYPES)
	written := make(map[typeid]bool, context.temp_allocator)
	pending: [dynamic]^runtime.Type_Info
	pending.allocator = context.temp_allocator
	for a in list {
		append(&pending, type_info_of(a.input), type_info_of(a.output))
	}
	interfaces := strings.builder_make(context.temp_allocator)
	for len(pending) > 0 {
		info := pop_front(&pending)
		if info.id in written {
			continue
		}
		written[info.id] = true
		s := reflect.type_info_base(info).variant.(^runtime.Type_Info_Struct)
		fmt.sbprintf(&interfaces, "  export interface %s {{\n", type_name(info))
		for i in 0 ..< int(s.field_count) {
			name, skip := field_name(s, i)
			if skip {
				continue
			}
			optional := omitted_when_empty(s, i)
			strings.write_string(&interfaces, "    ")
			write_json_string(&interfaces, name)
			fmt.sbprintf(&interfaces, "%s: %s;\n", "?" if optional else "", typescript(s.types[i], &pending))
		}
		strings.write_string(&interfaces, "  }\n")
	}
	strings.write_string(&b, strings.to_string(interfaces))
	sorted := slice.clone(list, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: Action) -> bool {return a.name < b.name})
	for a in sorted {
		fmt.sbprintf(
			&b,
			"  export const %s: Action<%s, %s>;\n",
			a.name,
			type_name(type_info_of(a.input)),
			type_name(type_info_of(a.output)),
		)
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private)
type_name :: proc(info: ^runtime.Type_Info) -> string {
	if named, is_named := info.variant.(^runtime.Type_Info_Named); is_named {
		return named.name
	}
	return fmt.tprintf("%v", info.id)
}

// A field's TypeScript type. A struct is named and queued for its own interface.
@(private)
typescript :: proc(info: ^runtime.Type_Info, pending: ^[dynamic]^runtime.Type_Info) -> string {
	base := reflect.type_info_base(info)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		return "string"
	case ^runtime.Type_Info_Boolean:
		return "boolean"
	case ^runtime.Type_Info_Integer, ^runtime.Type_Info_Float:
		return "number"
	case ^runtime.Type_Info_Enum:
		quoted := make([]string, len(v.names), context.temp_allocator)
		for name, i in v.names {
			quoted[i] = json_string(name, context.temp_allocator)
		}
		return strings.join(quoted, " | ", context.temp_allocator)
	case ^runtime.Type_Info_Union:
		return fmt.tprintf("%s | null", typescript(v.variants[0], pending))
	case ^runtime.Type_Info_Slice:
		return fmt.tprintf("Array<%s>", typescript(v.elem, pending))
	case ^runtime.Type_Info_Dynamic_Array:
		return fmt.tprintf("Array<%s>", typescript(v.elem, pending))
	case ^runtime.Type_Info_Array:
		return fmt.tprintf("Array<%s>", typescript(v.elem, pending))
	case ^runtime.Type_Info_Struct:
		append(pending, info)
		return type_name(info)
	}
	return "unknown"
}

// A JSON string literal, which is also a JavaScript one.
json_string :: proc(value: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_json_string(&b, value)
	return strings.to_string(b)
}

write_json_string :: proc(b: ^strings.Builder, value: string) {
	strings.write_byte(b, '"')
	for r in value {
		switch r {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0 ..< 0x20, 0x2028, 0x2029, '<':
			// '<' keeps "</script>" out of a document the text is placed in.
			fmt.sbprintf(b, `\u%04x`, r)
		case:
			strings.write_rune(b, r)
		}
	}
	strings.write_byte(b, '"')
}
