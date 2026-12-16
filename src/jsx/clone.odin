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
	// emit_element has already counted the root's depth.
	p.depth -= 1
	if deferred {
		// A component decides when its children are built, so their values are
		// taken now, in source order, and applied when it does.
		use_helper(p, .Clone_Child)
		jsx_emit(p, "(")
		jsx_emit(p, name)
		jsx_emit(p, ", [")
		values := 0
		emit_clone_node(p, &spec, el, &values)
		jsx_emit(p, "])")
	} else {
		emit_built_clone(p, &spec, el, name)
	}
	p.depth += 1
	if p.error.message != "" || spec.error.message != "" {
		if p.error.message == "" {
			p.error = spec.error
		}
		return
	}
	fmt.sbprintf(&p.clone_decls, "const %s = %s(%s);\n", name, helper_alias(p, .Template), strings.to_string(spec.output))
}

// A built clone is one function per use: it reaches each node that has work
// by a fixed path from the root, computed here, and runs that work in source
// order with one runtime call per attribute, event and hole, as a hand-written
// builder would. Every node is reached before any hole changes the tree.
Clone_Node :: struct {
	parent, index: int,
	needed:        bool,
}

Clone_Build :: struct {
	nodes:  [dynamic]Clone_Node,
	prefix: string,
	next:   int,
}

// The nodes of the prototype that the builder names: elements and hole
// markers, in the order emit_built_node meets them. A hole that is its
// element's only child has no marker; it fills the element itself.
clone_plan :: proc(p: ^Emitter, b: ^Clone_Build, el: ^k.JSXElement, parent, index: int, depth := 0) -> bool {
	// Emission reports the depth; the plan only stops.
	if depth > JSX_DEPTH_MAX {
		return false
	}
	id := len(b.nodes)
	append(&b.nodes, Clone_Node{parent, index, false})
	statics: [dynamic]Closed_Static
	statics.allocator = context.temp_allocator
	needed := !direct_static_attrs(p, el, &statics)
	sole := emits_one_child(p, el.children[:])
	position := 0
	for child in el.children {
		switch v in child {
		case ^k.JSXText:
			if jsx_clean_text(p.source[v.loc.start:v.loc.end], context.temp_allocator) != "" {
				position += 1
			}
			continue
		case ^k.JSXElement:
			if clone_node_ok(p, v) {
				needed = clone_plan(p, b, v, id, position, depth + 1) || needed
				position += 1
				continue
			}
		case ^k.JSXExpressionContainer:
			if _, empty := v.expression^.(^k.JSXEmptyExpression); empty {
				continue
			}
		case ^k.JSXFragment, ^k.JSXSpreadChild:
		}
		needed = true
		if !sole {
			append(&b.nodes, Clone_Node{id, position, true})
			position += 1
		}
	}
	b.nodes[id].needed = needed
	return needed
}

clone_node_name :: proc(b: ^Clone_Build, id: int) -> string {
	return fmt.tprintf("%s%d", b.prefix, id)
}

emit_built_clone :: proc(p: ^Emitter, spec: ^Emitter, el: ^k.JSXElement, name: string) {
	b := Clone_Build {
		prefix = jsx_helper_name(p.source, "__saba_n"),
	}
	b.nodes.allocator = context.temp_allocator
	clone_plan(p, &b, el, -1, 0)
	use_helper(p, .Built)
	jsx_emit(p, "(")
	jsx_emit(p, name)
	jsx_emit(p, ", (")
	jsx_emit(p, clone_node_name(&b, 0))
	jsx_emit(p, ") => {")
	// The last named child of each parent, to walk on from.
	last := make(map[int][2]int, allocator = context.temp_allocator)
	for node, id in b.nodes {
		if id == 0 || !node.needed {
			continue
		}
		jsx_emit(p, "const ")
		jsx_emit(p, clone_node_name(&b, id))
		jsx_emit(p, " = ")
		steps := node.index
		if previous, found := last[node.parent]; found {
			jsx_emit(p, clone_node_name(&b, previous[0]))
			steps -= previous[1]
		} else {
			jsx_emit(p, clone_node_name(&b, node.parent))
			jsx_emit(p, ".firstChild")
		}
		for _ in 0 ..< steps {
			jsx_emit(p, ".nextSibling")
		}
		jsx_emit(p, "; ")
		last[node.parent] = {id, node.index}
	}
	emit_built_node(p, spec, &b, el)
	jsx_emit(p, "})")
}

// Attributes the builder can apply one by one: named, each once, none that
// jsx() refuses or reads specially. Anything else takes the props object.
built_attrs_ok :: proc(el: ^k.JSXElement) -> bool {
	seen := make(map[string]bool, allocator = context.temp_allocator)
	for item in el.opening_element.attributes {
		attr, plain := item.(k.JSXAttribute)
		if !plain {
			return false
		}
		name: string
		switch n in attr.name {
		case k.JSXIdentifier:
			name = n.name
		case ^k.JSXNamespacedName:
			name = fmt.tprintf("%s:%s", n.namespace.name, n.name.name)
		}
		switch name {
		case "children", "innerHTML", "outerHTML", "textContent", "__proto__":
			return false
		}
		if name in seen {
			return false
		}
		seen[name] = true
		if value, present := attr.value.?; present {
			#partial switch v in value^ {
			case ^k.StringLiteral:
			case ^k.JSXExpressionContainer:
				if _, empty := v.expression^.(^k.JSXEmptyExpression); empty {
					return false // reported by emit_attributes
				}
			case:
				return false
			}
		}
	}
	return true
}

built_live_property :: proc(name: string) -> bool {
	return name == "value" || name == "checked" || name == "selected" || name == "muted"
}

built_event :: proc(name: string) -> bool {
	return len(name) > 2 && strings.equal_fold(name[:2], "on")
}

// One attribute's value: a reader for a live expression, the value otherwise.
emit_built_attr :: proc(p: ^Emitter, b: ^Clone_Build, node: string, attr: k.JSXAttribute, name: string) {
	value, present := attr.value.?
	if !present {
		use_helper(p, .Attr)
		jsx_emit(p, "(")
		jsx_emit(p, node)
		jsx_emit(p, ", ")
		jsx_quoted(p, name)
		jsx_emit(p, ", true); ")
		return
	}
	#partial switch v in value^ {
	case ^k.StringLiteral:
		use_helper(p, .Attr)
		jsx_emit(p, "(")
		jsx_emit(p, node)
		jsx_emit(p, ", ")
		jsx_quoted(p, name)
		jsx_emit(p, ", ")
		jsx_entity_string(p, p.source[v.loc.start + 1:v.loc.end - 1], v.loc)
		jsx_emit(p, "); ")
	case ^k.JSXExpressionContainer:
		event := built_event(name)
		hole := prepare_hole(p, v.expression, event || name == "ref")
		switch {
		case event:
			use_helper(p, .On)
		case name == "ref":
			use_helper(p, .Ref)
		case hole.live:
			use_helper(p, .Attr_Fn)
		case:
			use_helper(p, .Attr)
		}
		jsx_emit(p, "(")
		jsx_emit(p, node)
		if name != "ref" {
			jsx_emit(p, ", ")
			jsx_quoted(p, name)
		}
		jsx_emit(p, ", ")
		if hole.live && !event && name != "ref" {
			jsx_emit(p, "() => ")
		}
		emit_value(p, hole)
		jsx_emit(p, "); ")
	}
}

attr_name :: proc(attr: k.JSXAttribute) -> string {
	switch n in attr.name {
	case k.JSXIdentifier:
		return n.name
	case ^k.JSXNamespacedName:
		return fmt.tprintf("%s:%s", n.namespace.name, n.name.name)
	}
	return ""
}

emit_built_node :: proc(p: ^Emitter, spec: ^Emitter, b: ^Clone_Build, el: ^k.JSXElement) {
	p.depth += 1
	defer p.depth -= 1
	p.position = int(el.loc.start)
	note_origin(p, el.loc)
	if p.depth > JSX_DEPTH_MAX {
		jsx_fail(p, JSX_DEPTH_MESSAGE); return
	}
	id := b.next
	b.next += 1
	node := clone_node_name(b, id)
	tag := el.opening_element.name.(k.JSXIdentifier).name
	jsx_emit(spec, "[")
	jsx_quoted(spec, tag)
	statics: [dynamic]Closed_Static
	statics.allocator = context.temp_allocator
	props := ""
	built := false
	if direct_static_attrs(p, el, &statics) {
		jsx_emit(spec, ", [")
		for item, i in statics {
			if i > 0 {jsx_emit(spec, ", ")}
			jsx_quoted(spec, item.name)
			jsx_emit(spec, ", ")
			jsx_entity_string(spec, item.raw)
		}
		jsx_emit(spec, "]")
	} else if built_attrs_ok(el) {
		// Each name appears once, so a quoted attribute can sit in the
		// prototype and only the others run here.
		built = true
		jsx_emit(spec, ", [")
		count := 0
		for item in el.opening_element.attributes {
			static, ok := direct_static_attr(p, item.(k.JSXAttribute))
			if !ok {
				continue
			}
			if count > 0 {jsx_emit(spec, ", ")}
			count += 1
			jsx_quoted(spec, static.name)
			jsx_emit(spec, ", ")
			jsx_entity_string(spec, static.raw)
		}
		jsx_emit(spec, "]")
		for item in el.opening_element.attributes {
			attr := item.(k.JSXAttribute)
			name := attr_name(attr)
			if _, static := direct_static_attr(p, attr); !static && name != "ref" && !built_live_property(name) {
				emit_built_attr(p, b, node, attr, name)
			}
		}
	} else {
		jsx_emit(spec, ", null")
		{
			// The props object applies as jsx() applies it; its live properties
			// and ref follow the children.
			props = fmt.tprintf("%sp%d", b.prefix, id)
			jsx_emit(p, "const ")
			jsx_emit(p, props)
			jsx_emit(p, " = ")
			emit_attributes(p, el.opening_element, false)
			jsx_emit(p, ", ")
			jsx_emit(p, props)
			jsx_emit(p, "i = ")
			use_helper(p, .Props)
			jsx_emit(p, "(")
			jsx_emit(p, node)
			jsx_emit(p, ", ")
			jsx_emit(p, props)
			jsx_emit(p, "); ")
		}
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
			continue
		case ^k.JSXElement:
			if clone_node_ok(p, v) {
				jsx_emit(spec, ", ")
				emit_built_node(p, spec, b, v)
				continue
			}
		case ^k.JSXExpressionContainer:
			if _, empty := v.expression^.(^k.JSXEmptyExpression); empty {
				continue
			}
		case ^k.JSXFragment, ^k.JSXSpreadChild:
		}
		// A hole: the element itself when it is the only child, else a marker.
		// The only child starts as an empty Text the clone carries, so text
		// fills it without making a node.
		target := node
		if sole {
			jsx_emit(spec, `, ""`)
		} else {
			jsx_emit(spec, ", 0")
			target = clone_node_name(b, b.next)
			b.next += 1
		}
		emit_built_hole(p, child, target, sole)
	}
	if built {
		for item in el.opening_element.attributes {
			attr := item.(k.JSXAttribute)
			name := attr_name(attr)
			if _, static := direct_static_attr(p, attr); !static && built_live_property(name) {
				emit_built_attr(p, b, node, attr, name)
			}
		}
		for item in el.opening_element.attributes {
			attr := item.(k.JSXAttribute)
			if attr_name(attr) == "ref" {
				emit_built_attr(p, b, node, attr, "ref")
			}
		}
	} else if props != "" {
		use_helper(p, .After)
		jsx_emit(p, "(")
		jsx_emit(p, node)
		jsx_emit(p, ", ")
		jsx_emit(p, props)
		jsx_emit(p, "i, ")
		jsx_emit(p, props)
		jsx_emit(p, "); ")
	}
	jsx_emit(spec, "]")
}

emit_built_hole :: proc(p: ^Emitter, child: k.JSXChild, target: string, sole: bool) {
	value :: proc(p: ^Emitter, sole: bool, target: string) {
		use_helper(p, .Insert if sole else .Hole)
		jsx_emit(p, "(")
		jsx_emit(p, target)
		jsx_emit(p, ", ")
	}
	reader :: proc(p: ^Emitter, sole: bool, target: string, text: bool) {
		use_helper(p, .Insert_Fn if sole else .Hole_Fn)
		jsx_emit(p, "(")
		jsx_emit(p, target)
		jsx_emit(p, ", ")
		jsx_emit(p, "true, " if text else "false, ")
		jsx_emit(p, "() => ")
	}
	#partial switch v in child {
	case ^k.JSXElement:
		value(p, sole, target)
		emit_element(p, v, true)
	case ^k.JSXFragment:
		value(p, sole, target)
		emit_fragment(p, v, true)
	case ^k.JSXExpressionContainer:
		expr := v.expression
		spread, is_spread := expr^.(^k.SpreadElement)
		if is_spread {
			expr = spread.argument
		}
		if k.expression_inner_nil(expr) || k.get_expression_loc(expr).end <= k.get_expression_loc(expr).start {
			p.position = int(v.loc.start)
			jsx_fail(p, "Empty JSX spread child")
			return
		}
		hole := prepare_hole(p, expr)
		if hole.live {
			reader(p, sole, target, sole && !is_spread && produces_string(hole.expr))
		} else {
			value(p, sole, target)
		}
		emit_value(p, hole)
	case ^k.JSXSpreadChild:
		hole := prepare_hole(p, v.expression)
		if hole.live {
			reader(p, sole, target, false)
		} else {
			value(p, sole, target)
		}
		emit_value(p, hole)
	}
	jsx_emit(p, "); ")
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
