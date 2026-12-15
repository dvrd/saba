package saba_jsx

import "core:fmt"
import "core:slice"
import "core:strings"
import k "shared:kessel"

// A static subtree of intrinsic HTML elements is built once, as a prototype,
// and cloned for each use; only its dynamic parts run per element. Inside the
// subtree an element whose attributes are all quoted and written as they are
// (see direct_static_attrs) keeps them in the prototype. Any other element
// takes its props object at clone time and applies it exactly as jsx() does.
// A child that is not part of the prototype, such as a component, a fragment
// or an expression, becomes a hole filled in source order.
//
// The prototype is built from a spec with createElement, not parsed as HTML,
// so no parser rule (an implied tbody, a p closed by a block, the newline a
// pre drops) can make it differ from the elements jsx() builds.

// HTML elements the runtime creates with createElement and nothing more. A
// custom element (its name has a hyphen), SVG and MathML are left to jsx(),
// which chooses their namespace and upgrade timing.
clone_tag :: proc(name: string) -> bool {
	if html_only_tag(name) {
		return true
	}
	switch name {
	case "a", "abbr", "address", "audio", "bdi", "bdo", "canvas", "cite", "col", "colgroup",
	     "data", "del", "details", "dfn", "dialog", "fieldset", "form", "hgroup", "ins",
	     "kbd", "legend", "mark", "menu", "meter", "optgroup", "option", "picture",
	     "progress", "q", "s", "samp", "search", "select", "source", "sub", "summary",
	     "sup", "textarea", "time", "u", "var", "wbr", "br", "hr":
		return true
	}
	return false
}

// An element that can be a node of a prototype. Anything the ordinary
// emitter would report keeps that emitter, so the diagnostic is the same.
clone_node_ok :: proc(p: ^Emitter, el: ^k.JSXElement) -> bool {
	tag, intrinsic := el.opening_element.name.(k.JSXIdentifier)
	if !intrinsic || !clone_tag(tag.name) || slice.contains(p.slot_roots[:], el.loc.start) {
		return false
	}
	previous := el.opening_element.loc.start
	for item in el.opening_element.attributes {
		loc: k.Loc
		switch v in item {
		case ^k.JSXSpreadAttribute:
			loc = v.loc
		case k.JSXAttribute:
			loc = v.loc
		}
		if loc.start == previous {
			return false
		}
		previous = loc.end
	}
	for child in el.children {
		#partial switch v in child {
		case ^k.JSXText:
			clean := jsx_clean_text(p.source[v.loc.start:v.loc.end], context.temp_allocator)
			if clean == "" {continue}
			if void_tag(tag.name) || !direct_text_ok(p, clean) {return false}
		case ^k.JSXExpressionContainer:
			if empty, is_empty := v.expression^.(^k.JSXEmptyExpression); is_empty {
				// A malformed comment is reported by the ordinary emitter.
				if !empty_jsx_hole(p.source[empty.loc.start:empty.loc.end]) {return false}
				continue
			}
			if void_tag(tag.name) {return false}
		case:
			if void_tag(tag.name) {return false}
		}
	}
	return true
}

// Elements the prototype would hold.
clone_elements :: proc(p: ^Emitter, el: ^k.JSXElement, depth: int) -> int {
	if depth > JSX_DEPTH_MAX {
		return 0
	}
	count := 1
	for child in el.children {
		if v, element := child.(^k.JSXElement); element && clone_node_ok(p, v) {
			count += clone_elements(p, v, depth + 1)
		}
	}
	return count
}

// Cloning pays once the prototype holds two elements or more; one element is
// as cheap to create.
clone_root :: proc(p: ^Emitter, el: ^k.JSXElement) -> bool {
	return clone_node_ok(p, el) && clone_elements(p, el, 0) >= 2
}

emit_clone :: proc(p: ^Emitter, el: ^k.JSXElement, deferred: bool) {
	spec := Emitter {
		source = p.source,
		file   = p.file,
		output = strings.builder_make(context.temp_allocator),
	}
	name := jsx_helper_name(p.source, fmt.tprintf("__saba_t%d", p.clones))
	p.clones += 1
	use_helper(p, .Clone_Child if deferred else .Clone)
	jsx_emit(p, "(")
	jsx_emit(p, name)
	jsx_emit(p, ", [")
	values := 0
	// emit_element has already counted the root's depth.
	p.depth -= 1
	emit_clone_node(p, &spec, el, &values)
	p.depth += 1
	jsx_emit(p, "])")
	if p.error.message != "" || spec.error.message != "" {
		if p.error.message == "" {
			p.error = spec.error
		}
		return
	}
	fmt.sbprintf(&p.clone_decls, "const %s = %s(%s);\n", name, helper_alias(p, .Template), strings.to_string(spec.output))
}

clone_value :: proc(p: ^Emitter, values: ^int) {
	if values^ > 0 {
		jsx_emit(p, ", ")
	}
	values^ += 1
}

emit_clone_node :: proc(p: ^Emitter, spec: ^Emitter, el: ^k.JSXElement, values: ^int) {
	p.depth += 1
	defer p.depth -= 1
	p.position = int(el.loc.start)
	note_origin(p, el.loc)
	if p.depth > JSX_DEPTH_MAX {
		jsx_fail(p, JSX_DEPTH_MESSAGE); return
	}
	tag := el.opening_element.name.(k.JSXIdentifier).name
	jsx_emit(spec, "[")
	jsx_quoted(spec, tag)
	statics: [dynamic]Closed_Static
	statics.allocator = context.temp_allocator
	if direct_static_attrs(p, el, &statics) {
		jsx_emit(spec, ", [")
		for item, i in statics {
			if i > 0 {jsx_emit(spec, ", ")}
			jsx_quoted(spec, item.name)
			jsx_emit(spec, ", ")
			jsx_entity_string(spec, item.raw)
		}
		jsx_emit(spec, "]")
	} else {
		jsx_emit(spec, ", null")
		clone_value(p, values)
		emit_attributes(p, el.opening_element, false)
	}
	sole := emits_one_child(p, el.children[:])
	for child in el.children {
		if p.error.message != "" {
			return
		}
		switch v in child {
		case ^k.JSXText:
			clean := jsx_clean_text(p.source[v.loc.start:v.loc.end], context.temp_allocator)
			if clean != "" {
				jsx_emit(spec, ", ")
				jsx_entity_string(spec, clean)
			}
		case ^k.JSXElement:
			jsx_emit(spec, ", ")
			if clone_node_ok(p, v) {
				emit_clone_node(p, spec, v, values)
			} else {
				jsx_emit(spec, "0")
				clone_value(p, values)
				emit_element(p, v, true)
			}
		case ^k.JSXFragment:
			jsx_emit(spec, ", 0")
			clone_value(p, values)
			emit_fragment(p, v, true)
		case ^k.JSXExpressionContainer:
			expr := v.expression
			if _, empty := expr^.(^k.JSXEmptyExpression); empty {
				continue
			}
			spread, is_spread := expr^.(^k.SpreadElement)
			if is_spread {
				expr = spread.argument
			}
			if k.expression_inner_nil(expr) ||
			   k.get_expression_loc(expr).end <= k.get_expression_loc(expr).start {
				p.position = int(v.loc.start)
				jsx_fail(p, "Empty JSX spread child")
				return
			}
			jsx_emit(spec, ", 0")
			clone_value(p, values)
			emit_binding(p, prepare_hole(p, expr), sole && !is_spread)
		case ^k.JSXSpreadChild:
			jsx_emit(spec, ", 0")
			clone_value(p, values)
			emit_binding(p, prepare_hole(p, v.expression))
		}
	}
	jsx_emit(spec, "]")
}
