package saba_actions

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:reflect"
import "core:strconv"
import "core:strings"

// Form fields arrive as text. They are turned into the JSON the input type
// would take, so a form and a script go through one decoder and are held to
// the same rules. A field's name is its JSON key; a nested struct's fields are
// "outer.inner"; a slice repeats its name, or numbers each element of a slice
// of structs ("lines.0.amount"). A name that is no field is ignored: forms
// carry buttons and other controls.
form_json :: proc(
	body: string,
	input: typeid,
	allocator := context.allocator,
) -> (
	document: string,
	errors: []Field_Error,
	ok: bool,
) {
	fields, decoded := form_fields(body, allocator)
	if !decoded {
		return "", nil, false
	}
	f := Form{fields = fields, allocator = allocator}
	f.out = strings.builder_make(allocator)
	f.errors.allocator = allocator
	form_value(&f, type_info_of(input), "", true)
	return strings.to_string(f.out), f.errors[:], true
}

Form_Field :: struct {
	name, value: string,
}

// application/x-www-form-urlencoded: '&'-separated pairs, '+' for a space,
// percent escapes. A malformed escape refuses the body.
form_fields :: proc(body: string, allocator := context.allocator) -> ([]Form_Field, bool) {
	fields: [dynamic]Form_Field
	fields.allocator = allocator
	rest := body
	for pair in strings.split_iterator(&rest, "&") {
		if pair == "" {
			continue
		}
		name, value := pair, ""
		if equals := strings.index_byte(pair, '='); equals >= 0 {
			name, value = pair[:equals], pair[equals + 1:]
		}
		decoded_name, name_ok := form_decode(name, allocator)
		decoded_value, value_ok := form_decode(value, allocator)
		if !name_ok || !value_ok {
			return nil, false
		}
		append(&fields, Form_Field{decoded_name, decoded_value})
	}
	return fields[:], true
}

@(private)
form_decode :: proc(text: string, allocator: runtime.Allocator) -> (string, bool) {
	spaced, _ := strings.replace_all(text, "+", " ", allocator)
	if !strings.contains_rune(spaced, '%') {
		return spaced, true
	}
	return net.percent_decode(spaced, allocator)
}

@(private)
Form :: struct {
	fields:    []Form_Field,
	out:       strings.Builder,
	errors:    [dynamic]Field_Error,
	allocator: runtime.Allocator,
}

@(private)
form_values :: proc(f: ^Form, name: string) -> []string {
	found: [dynamic]string
	found.allocator = f.allocator
	for field in f.fields {
		if field.name == name {
			append(&found, field.value)
		}
	}
	return found[:]
}

@(private)
form_present :: proc(f: ^Form, name: string) -> bool {
	for field in f.fields {
		if field.name == name || strings.has_prefix(field.name, name) && len(field.name) > len(name) && field.name[len(name)] == '.' {
			return true
		}
	}
	return false
}

// Writes the JSON for one value named name, or null when the form says
// nothing a field can be taken from. top is the input struct itself.
@(private)
form_value :: proc(f: ^Form, info: ^runtime.Type_Info, name: string, top := false) {
	base := reflect.type_info_base(info)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Struct:
		strings.write_byte(&f.out, '{')
		first := true
		for i in 0 ..< int(v.field_count) {
			key, skip := field_name(v, i)
			if skip {
				continue
			}
			path := key if top else fmt.aprintf("%s.%s", name, key, allocator = f.allocator)
			// A field the form leaves out keeps its zero value, as a JSON key
			// left out does; an unchecked checkbox sends nothing and is false.
			if !form_present(f, path) {
				continue
			}
			if !first {
				strings.write_byte(&f.out, ',')
			}
			first = false
			write_json_string(&f.out, key)
			strings.write_byte(&f.out, ':')
			form_value(f, v.types[i], path)
		}
		strings.write_byte(&f.out, '}')
	case ^runtime.Type_Info_Union:
		values := form_values(f, name)
		if len(values) == 0 && !form_present(f, name) || len(values) == 1 && values[0] == "" {
			strings.write_string(&f.out, "null")
			return
		}
		form_value(f, v.variants[0], name)
	case ^runtime.Type_Info_Slice:
		form_list(f, v.elem, name)
	case ^runtime.Type_Info_Dynamic_Array:
		form_list(f, v.elem, name)
	case ^runtime.Type_Info_Array:
		form_list(f, v.elem, name)
	case:
		values := form_values(f, name)
		form_scalar(f, base, name, values[len(values) - 1] if len(values) > 0 else "")
	}
}

@(private)
form_list :: proc(f: ^Form, elem: ^runtime.Type_Info, name: string) {
	strings.write_byte(&f.out, '[')
	if _, is_struct := reflect.type_info_base(elem).variant.(^runtime.Type_Info_Struct); is_struct {
		for index := 0;; index += 1 {
			path := fmt.aprintf("%s.%d", name, index, allocator = f.allocator)
			if !form_present(f, path) {
				break
			}
			if index > 0 {
				strings.write_byte(&f.out, ',')
			}
			form_value(f, elem, path)
		}
	} else {
		for value, index in form_values(f, name) {
			if index > 0 {
				strings.write_byte(&f.out, ',')
			}
			form_scalar(f, reflect.type_info_base(elem), name, value)
		}
	}
	strings.write_byte(&f.out, ']')
}

// The messages are Saba's defaults for a value a form control should not have
// sent; a page that wants other words maps the field to its own.
@(private)
form_scalar :: proc(f: ^Form, base: ^runtime.Type_Info, name, value: string) {
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		write_json_string(&f.out, value)
	case ^runtime.Type_Info_Boolean:
		switch value {
		case "on", "true", "1":
			strings.write_string(&f.out, "true")
		case "", "off", "false", "0":
			strings.write_string(&f.out, "false")
		case:
			form_refuse(f, name, "Choose yes or no")
		}
	case ^runtime.Type_Info_Integer:
		text := strings.trim_space(value)
		if _, parsed := strconv.parse_i128(text); parsed && text != "" && !strings.has_prefix(text, "+") && strings.trim_left(text, "-0123456789") == "" {
			strings.write_string(&f.out, text)
		} else {
			form_refuse(f, name, "Enter a whole number")
		}
	case ^runtime.Type_Info_Float:
		text := strings.trim_space(value)
		if _, parsed := strconv.parse_f64(text); parsed && text != "" && strings.trim_left(text, "-0123456789.eE+") == "" {
			strings.write_string(&f.out, text)
		} else {
			form_refuse(f, name, "Enter a number")
		}
	case ^runtime.Type_Info_Enum:
		for option in v.names {
			if option == value {
				write_json_string(&f.out, value)
				return
			}
		}
		form_refuse(f, name, "Choose one of the options")
	case:
		form_refuse(f, name, "This field cannot be sent from a form")
	}
}

// The JSON stays well formed with a null in the refused value's place; the
// action never runs while a field is refused.
@(private)
form_refuse :: proc(f: ^Form, name, message: string) {
	strings.write_string(&f.out, "null")
	append(&f.errors, Field_Error{name, message})
}
