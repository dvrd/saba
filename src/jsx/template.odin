package saba_jsx

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import k "shared:kessel"

// html is inserted inside the inert page host. javascript preserves the normal
// module exports and adds __sabaAttach(host, props) on supported pages.
// reason says why a page without a compile error is not supported.
Page_Template :: struct {
	supported:                         bool,
	html, javascript, title, manifest: string,
	reason:                            string,
	// Where a page's html goes in a layout's (see compile_layout_template).
	outlet:                            int,
}

Template_Function :: struct {
	loc:  k.Loc,
	root: ^k.JSXElement,
	tree: union {
		^k.Expression,
		^k.FunctionDeclaration,
	},
}

Template_Target :: struct {
	tag:                     string, // Empty means an owned pair of comment markers.
	parent, instance, local: int,
}

Template_Build :: struct {
	p:                               ^Emitter,
	html:                            strings.Builder,
	declarations:                    strings.Builder,
	targets:                         [dynamic]Template_Target,
	components:                      map[string]Template_Function,
	names:                           map[string]int,
	expanding:                       map[string]bool,
	attach, setup_prefix:            string,
	instances, instance, next_local: int,
	// Source-map entries of each staged instance, by where its text begins
	// in declarations.
	staged:                          [dynamic]Staged_Origins,
	// Status and Loading are the runtime's own, imported under those names.
	status_branches:                 bool,
	// Server actions imported from saba/actions, by local name. A form whose
	// action is one of them is written to post to it before any script runs.
	actions:                         map[string]string,
	// The local name of the runtime's FieldError, or "".
	field_error:                     string,
	// In a layout, the local name of the runtime's Page, how many <Page />
	// were written, and where the last one's page goes in html.
	page:                            string,
	outlets, outlet:                 int,
	// How often the import itself writes that name. More means a local
	// binding shadows it somewhere.
	page_names:                      int,
}

// An instance's code is built apart and placed among the declarations later.
// Its entries are counted from the start of its own text, then moved to where
// the declarations land in the module.
Staged_Origins :: struct {
	line, column: int,
	entries:      []Source_Entry,
}

return_element :: proc(expr: ^k.Expression) -> ^k.JSXElement {
	if expr == nil {
		return nil
	}
	#partial switch v in expr^ {
	case ^k.ParenthesizedExpression:
		return return_element(v.expression)
	case ^k.JSXElement:
		return v
	}
	return nil
}

body_element :: proc(body: []^k.Statement) -> ^k.JSXElement {
	if len(body) == 0 {
		return nil
	}
	for statement in body[:len(body) - 1] {
		// A setup expression or declaration can fail during activation. Only
		// accept a tail return when earlier control flow cannot return elsewhere.
		#partial switch _ in statement^ {
		case ^k.VariableDeclaration,
		     ^k.FunctionDeclaration,
		     ^k.ExpressionStatement,
		     ^k.EmptyStatement:
		case:
			return nil
		}
	}
	ret, ok := body[len(body) - 1]^.(^k.ReturnStatement)
	if !ok {
		return nil
	}
	expr, _ := ret.argument.?
	return return_element(expr)
}

// A clone of a named function introduces a new self binding. If the author
// reads that binding or renders it recursively, retain the original function.
check_self_binding :: proc(fn: Template_Function, name: string) -> Template_Function {
	if fn.root != nil && name != "" {
		names := make(map[string]int)
		visit_tree(fn.tree, nil, nil, &names, true)
		if names[name] > 1 {
			return {}
		}
	}
	return fn
}

template_declaration :: proc(d: ^k.FunctionDeclaration) -> Template_Function {
	if d.async || d.generator {
		return {}
	}
	name := ""
	if binding, ok := d.id.?; ok {
		name = binding.name
	}
	return check_self_binding({d.loc, body_element(d.body.body[:]), d}, name)
}

template_function :: proc(expr: ^k.Expression) -> (fn: Template_Function) {
	if expr == nil {
		return
	}
	fn.tree = expr
	#partial switch v in expr^ {
	case ^k.FunctionExpression:
		if !v.async && !v.generator {
			fn.loc, fn.root = v.loc, body_element(v.body.body[:])
			if binding, ok := v.id.?; ok {
				return check_self_binding(fn, binding.name)
			}
		}
	case ^k.ArrowFunctionExpression:
		if !v.async {
			fn.loc = v.loc
			switch body in v.body {
			case ^k.Expression:
				fn.root = return_element(body)
			case ^k.BlockStatement:
				fn.root = body_element(body.body[:])
			}
		}
	case ^k.ParenthesizedExpression:
		return template_function(v.expression)
	}
	return
}

record_variables :: proc(
	b: ^Template_Build,
	decl: ^k.VariableDeclaration,
	exported: bool,
	title: ^string,
) {
	if decl.kind != .Const {
		return
	}
	for v in decl.declarations {
		id, ok := v.id.(^k.Identifier)
		expr, has_init := v.init.?
		if !ok || !has_init {
			continue
		}
		if exported && id.name == "title" {
			if literal, found := expr^.(^k.StringLiteral); found {
				title^ = literal.value
			}
		}
		if fn := template_function(expr); fn.root != nil {
			b.components[id.name] = fn
		}
	}
}

extract_page :: proc(
	p: ^Emitter,
	program: ^k.Program,
	allocator: mem.Allocator,
	layout := false,
) -> (
	page: Page_Template,
) {
	// Reserve the public attachment export. Reuse the legacy entry if authored
	// code already owns that spelling (including an escaped identifier).
	if jsx_helper_name(p.source, "__sabaAttach") != "__sabaAttach" {
		page.reason = "the module already declares __sabaAttach"
		return
	}
	b := Template_Build {
		p            = p,
		html         = strings.builder_make(),
		declarations = strings.builder_make(),
		components   = make(map[string]Template_Function),
		names        = make(map[string]int),
		expanding    = make(map[string]bool),
		actions      = make(map[string]string),
		attach       = jsx_helper_name(p.source, "__saba_template"),
		setup_prefix = jsx_helper_name(p.source, "__saba_instance"),
	}
	{
		status, loading := false, false
		for statement in program.body {
			imp, ok := statement^.(^k.ImportDeclaration)
			if !ok || len(imp.attributes) != 0 || imp.phase != "" || imp.import_kind == .Type {
				continue
			}
			from := imp.source.value
			if from == "saba/actions" || from == ACTIONS_MODULE_URL {
				for spec in imp.specifiers {
					if named, is_named := spec^.(k.ImportSpecifier); is_named {
						b.actions[named.local.name] = named.imported.name
					}
				}
				continue
			}
			if from != JSX_RUNTIME_URL && from != "saba" {
				continue
			}
			for spec in imp.specifiers {
				named, is_named := spec^.(k.ImportSpecifier)
				if !is_named {
					continue
				}
				if named.imported.name == "FieldError" {
					b.field_error = named.local.name
				}
				if layout && named.imported.name == "Page" {
					b.page = named.local.name
					declared := make(map[string]int)
					visit_tree(imp, nil, nil, &declared)
					b.page_names = declared[b.page]
				}
				if named.local.name != named.imported.name || from != JSX_RUNTIME_URL {
					continue
				}
				status ||= named.local.name == "Status"
				loading ||= named.local.name == "Loading"
			}
		}
		b.status_branches = status && loading
	}
	root: Template_Function
	root_name, title: string
	has_default := false
	for s in program.body {
		#partial switch st in s^ {
		case ^k.FunctionDeclaration:
			if name, named := st.id.?; named {
				b.components[name.name] = template_declaration(st)
			}
		case ^k.VariableDeclaration:
			record_variables(&b, st, false, &title)
		case ^k.ExportNamedDeclaration:
			if d, ok := st.declaration.?; ok {
				#partial switch decl in d^ {
				case ^k.VariableDeclaration:
					record_variables(&b, decl, true, &title)
				case ^k.FunctionDeclaration:
					if name, named := decl.id.?; named {
						b.components[name.name] = template_declaration(decl)
					}
				}
			}
		case ^k.ExportDefaultDeclaration:
			has_default = true
			switch decl in st.declaration^ {
			case ^k.Expression:
				root = template_function(decl)
				if id, ok := decl^.(^k.Identifier); ok {
					root_name = id.name
				}
			case ^k.Declaration:
				if fn, ok := decl^.(^k.FunctionDeclaration); ok {
					root = template_declaration(fn)
				}
			}
		}
	}
	visit_tree(program.body, nil, nil, &b.names)
	if root_name != "" && b.names[root_name] == 2 {
		root = b.components[root_name]
	}
	switch {
	case !has_default:
		page.reason = "the module has no default export"
		return
	case root.root == nil:
		page.reason = "the default export must be a synchronous function, declared once, whose last statement is return <element> after only declarations and expression statements"
		return
	case b.names["eval"] != 0:
		page.reason = "the module uses eval"
		return
	case !template_intrinsic(root.root, ""):
		page.reason = fmt.aprintf(
			"the root element <%s> cannot be a template root; use main, div, section, article, form or another plain block element",
			tag_of(root.root),
			allocator = allocator,
		)
		return
	}
	setup := template_instance(&b, root, -1)
	if p.error.message != "" {
		return
	}
	if layout && b.outlets != 1 {
		page.reason = "a layout places its page with one <Page /> from \"saba\", in its own markup and not inside a branch or an imported component"
		if b.outlets > 1 {
			page.reason = "a layout has one <Page />, and this one has more"
		}
		return
	}
	manifest, marshal_error := json.marshal(b.targets[:])
	if marshal_error != nil {
		jsx_fail(p, "Could not encode the template targets"); return
	}
	jsx_emit(p, fmt.tprintf("\nimport * as %s from \"/__saba/attach.js\";\n", b.attach))
	if p.unmapped == 0 {
		for chunk in b.staged {
			for entry in chunk.entries {
				placed := entry
				if entry.generated_line == 0 {
					placed.generated_column += chunk.column + (p.gen_col if chunk.line == 0 else 0)
				}
				placed.generated_line += p.gen_line + chunk.line
				append(&p.origins, placed)
			}
		}
	}
	jsx_emit(p, strings.to_string(b.declarations))
	jsx_emit(p, "export function __sabaAttach(host, props) { return ")
	jsx_emit(p, fmt.tprintf("%s.attach(host, %s, () => ", b.attach, string(manifest)))
	use_helper(p, .Factory)
	jsx_emit(p, fmt.tprintf("(%s, props)); }\n", setup))
	return {
		supported = true,
		html = strings.clone(strings.to_string(b.html), allocator),
		title = strings.clone(title, allocator),
		manifest = strings.clone(string(manifest), allocator),
		outlet = b.outlet,
	}
}

// Clone the component's setup expression at module scope for this occurrence.
// All its original imports, locals and lexical captures keep their scope. The
// specialized return uses existing DOM targets. Its public component continues
// to use ordinary JSX construction for subsequently mounted instances.
template_instance :: proc(b: ^Template_Build, fn: Template_Function, parent: int) -> string {
	name := fmt.aprintf("%s_%d", b.setup_prefix, b.instances)
	previous_instance, previous_local := b.instance, b.next_local
	b.instance, b.next_local = b.instances, 0
	b.instances += 1
	defer {b.instance, b.next_local = previous_instance, previous_local}
	p := b.p
	previous := p.output
	p.output = strings.builder_make()
	// The clone is staged here and emitted again with the declarations. Its
	// entries are counted from the start of the staged text and placed at that
	// later emission.
	staged_line, staged_col := p.gen_line, p.gen_col
	previous_origins := p.origins
	p.origins = make([dynamic]Source_Entry)
	p.gen_line, p.gen_col = 0, 0
	nodes: [dynamic]Syntax
	visit_tree(fn.tree, &nodes, nil)
	before, after: [dynamic]Syntax
	for node in nodes {
		if node.loc.end <= fn.root.loc.start {
			append(&before, node)
		}
		if node.loc.start >= fn.root.loc.end {
			append(&after, node)
		}
	}
	emit_span(p, {fn.loc.start, fn.root.loc.start}, before[:])
	template_element(b, fn.root, parent)
	emit_span(p, {fn.root.loc.end, fn.loc.end}, after[:])
	written := strings.to_string(b.declarations)
	opening := fmt.tprintf("const %s = (", name)
	append(
		&b.staged,
		Staged_Origins {
			line = strings.count(written, "\n"),
			column = len(written) - (strings.last_index_byte(written, '\n') + 1) + len(opening),
			entries = p.origins[:],
		},
	)
	fmt.sbprintf(&b.declarations, "%s%s);\n", opening, strings.to_string(p.output))
	p.output = previous
	p.origins = previous_origins
	p.gen_line, p.gen_col = staged_line, staged_col
	return name
}

html_text :: proc(w: ^strings.Builder, text: string) {
	for c in text {
		switch c {
		case '\r':
			strings.write_string(w, "&#13;")
		case '&':
			strings.write_string(w, "&amp;")
		case '<':
			strings.write_string(w, "&lt;")
		case '>':
			strings.write_string(w, "&gt;")
		case '"':
			strings.write_string(w, "&quot;")
		case:
			strings.write_rune(w, c)
		}
	}
}

tag_of :: proc(el: ^k.JSXElement) -> string {
	return k.jsx_element_name_string(el.opening_element.name)
}

template_intrinsic :: proc(el: ^k.JSXElement, parent: string) -> bool {
	tag := tag_of(el)
	// Content models with automatic closing, raw text or foreign insertion
	// rules stay in a browser-owned range unless their context is known.
	switch tag {
	case "main",
	     "article",
	     "section",
	     "header",
	     "footer",
	     "aside",
	     "nav",
	     "div",
	     "span",
	     "p",
	     "h1",
	     "h2",
	     "h3",
	     "h4",
	     "h5",
	     "h6",
	     "output",
	     "b",
	     "strong",
	     "i",
	     "em",
	     "small",
	     "button",
	     "input",
	     "img",
	     "label",
	     "a",
	     "form",
	     "ul",
	     "ol",
	     "li",
	     "br",
	     "table",
	     "caption",
	     "thead",
	     "tbody",
	     "tfoot",
	     "tr",
	     "th",
	     "td":
	case:
		return false
	}
	if (tag == "br" || tag == "input" || tag == "img") && len(el.children) > 0 {
		return false
	}

	switch parent {
	case "ul", "ol":
		if tag != "li" {
			return false
		}
	case "table":
		if tag != "thead" && tag != "tbody" && tag != "tfoot" && tag != "caption" {
			return false
		}
	case "thead", "tbody", "tfoot":
		if tag != "tr" {
			return false
		}
	case "tr":
		if tag != "td" && tag != "th" {
			return false
		}
	case "p",
	     "span",
	     "b",
	     "i",
	     "em",
	     "strong",
	     "small",
	     "output",
	     "a",
	     "button",
	     "label",
	     "h1",
	     "h2",
	     "h3",
	     "h4",
	     "h5",
	     "h6":
		switch tag {
		case "span", "b", "i", "em", "strong", "small", "output", "br", "input", "img", "a":
		case:
			return false
		}
	}
	switch tag {
	case "li":
		if parent != "ul" && parent != "ol" {
			return false
		}
	case "thead", "tbody", "tfoot", "caption":
		if parent != "table" {
			return false
		}
	case "tr":
		if parent != "thead" && parent != "tbody" && parent != "tfoot" {
			return false
		}
	case "td", "th":
		if parent != "tr" {
			return false
		}
	}
	return true
}

template_position :: proc(
	b: ^Template_Build,
	el: ^k.JSXElement,
	parent: int,
	parent_tag: string,
) -> bool {
	if !template_intrinsic(el, parent_tag) {
		return false
	}
	// The HTML parser ignores nested <form> even across an intervening div,
	// and closes an open <a> or <button> before another.
	tag := tag_of(el)
	if tag == "form" || tag == "a" || tag == "button" {
		for i := parent; i >= 0; i = b.targets[i].parent {
			ancestor := b.targets[i].tag
			if ancestor == tag || (tag != "form" && (ancestor == "a" || ancestor == "button")) {
				return false
			}
		}
	}
	return true
}

attribute_html_name :: proc(key: string) -> string {
	switch key {
	case "className":
		return "class"
	case "htmlFor":
		return "for"
	}
	return key
}

write_static_attributes :: proc(b: ^Template_Build, attrs: []k.JSXAttributeItem) {
	// An unknown spread may override any earlier attribute. Emit only the
	// final known value for a given name after the last spread.
	last := make(map[string]int)
	start := 0
	for item, i in attrs {
		switch attr in item {
		case ^k.JSXSpreadAttribute:
			start = i + 1
		case k.JSXAttribute:
			if name, ok := attr.name.(k.JSXIdentifier); ok {
				last[attribute_html_name(name.name)] = i
			}
		}
	}
	for item, i in attrs {
		attr, ok := item.(k.JSXAttribute)
		if !ok || i < start {
			continue
		}
		name, named := attr.name.(k.JSXIdentifier)
		key := attribute_html_name(name.name)
		if !named || last[key] != i {
			continue
		}
		switch key {
		case "id",
		     "class",
		     "for",
		     "role",
		     "title",
		     "type",
		     "name",
		     "placeholder",
		     "disabled",
		     "readonly",
		     "required",
		     "lang",
		     "dir",
		     "tabindex",
		     "colspan",
		     "rowspan",
		     "scope",
		     "value",
		     "alt",
		     "width",
		     "height",
		     "target",
		     "rel",
		     "hreflang",
		     "loading",
		     "decoding",
		     "fetchpriority",
		     "method",
		     "autocomplete",
		     "min",
		     "max",
		     "step",
		     "minlength",
		     "maxlength",
		     "inputmode",
		     "enterkeyhint":
		case "href", "src", "action", "formaction":
			// A link or a source works before the script runs. The runtime
			// refuses a javascript: URL here, so the build writes only a
			// value that plainly is not one (see direct_url_ok).
			value, present := attr.value.?
			if !present {
				continue
			}
			literal, is_literal := value^.(^k.StringLiteral)
			if !is_literal || !direct_url_ok(key, b.p.source[literal.loc.start + 1:literal.loc.end - 1]) {
				continue
			}
		case:
			if !(strings.has_prefix(key, "aria-") || strings.has_prefix(key, "data-")) ||
			   strings.has_prefix(strings.to_lower(key), "data-saba-") {
				continue
			}
		}
		value := ""
		if strings.has_prefix(key, "aria-") || strings.has_prefix(key, "data-") || key == "value" {
			value = "true"
		}
		if expr, present := attr.value.?; present {
			v, literal := expr^.(^k.StringLiteral)
			if !literal {
				continue
			}
			value = jsx_decode_text(b.p, b.p.source[v.loc.start + 1:v.loc.end - 1], v.loc)
		}
		fmt.sbprintf(&b.html, " %s=\"", key)
		html_text(&b.html, value)
		strings.write_byte(&b.html, '"')
	}
}

template_element :: proc(b: ^Template_Build, el: ^k.JSXElement, parent: int) {
	p := b.p
	p.depth += 1
	defer p.depth -= 1
	if p.depth > JSX_DEPTH_MAX {
		p.position = int(el.loc.start)
		jsx_fail(p, JSX_DEPTH_MESSAGE)
		return
	}
	tag := tag_of(el)
	target := len(b.targets)
	local := b.next_local
	b.next_local += 1
	append(&b.targets, Template_Target{tag, parent, b.instance, local})
	fmt.sbprintf(&b.html, "<%s data-saba-node=\"%d\"", tag, local)
	if local == 0 {
		fmt.sbprintf(&b.html, " data-saba-instance=\"%d\"", b.instance)
	}
	if tag == "form" {
		if name, found := form_action(b, el); found {
			// The server refuses an action name that is not an identifier.
			if javascript_name(name) {
				fmt.sbprintf(&b.html, " method=\"post\" action=\"%s%s\" data-saba-form=\"%s\"", ACTIONS_PATH, name, name)
			}
		}
	}
	write_static_attributes(b, el.opening_element.attributes[:])
	strings.write_byte(&b.html, '>')
	jsx_emit(p, fmt.tprintf("%s.element(%d, ", b.attach, target))
	emit_attributes(p, el.opening_element, false)
	for child in el.children {
		template_child(b, child, target, tag)
	}
	jsx_emit(p, ")")
	if tag != "br" && tag != "input" && tag != "img" {
		fmt.sbprintf(&b.html, "</%s>", tag)
	}
}

// HTML moves non-whitespace table text out of its parent. Keep that text in
// its original runtime position by inserting it only after the parser finishes.
template_text_allowed :: proc(text, parent: string) -> bool {
	if strings.contains(text, "\x00") {
		return false
	}
	switch parent {
	case "table", "thead", "tbody", "tfoot", "tr":
		return strings.trim(text, " \t\n\r\f") == ""
	}
	return true
}

template_child :: proc(b: ^Template_Build, child: k.JSXChild, parent: int, parent_tag: string) {
	p := b.p
	switch v in child {
	case ^k.JSXText:
		text := jsx_decode_text(p, jsx_clean_text(p.source[v.loc.start:v.loc.end]), v.loc)
		if template_text_allowed(text, parent_tag) {
			html_text(&b.html, text)
			return
		}
	case ^k.JSXFragment:
		for ch in v.children {template_child(b, ch, parent, parent_tag)}
		return
	case ^k.JSXElement:
		name := tag_of(v)
		if b.page != "" && name == b.page && b.names[name] == b.page_names {
			page_outlet(b, v, parent)
			return
		}
		if template_position(b, v, parent, parent_tag) {
			jsx_emit(p, ", ")
			template_element(b, v, parent)
			return
		}
		if slot, is_slot := field_error_slot(b, v, parent_tag); is_slot {
			target := len(b.targets)
			local := b.next_local
			b.next_local += 1
			append(&b.targets, Template_Target{"output", parent, b.instance, local})
			fmt.sbprintf(&b.html, "<output data-saba-node=\"%d\"", local)
			if local == 0 {
				fmt.sbprintf(&b.html, " data-saba-instance=\"%d\"", b.instance)
			}
			strings.write_string(&b.html, " data-saba-error=\"")
			html_text(&b.html, slot)
			strings.write_string(&b.html, "\" aria-live=\"polite\"></output>")
			jsx_emit(p, fmt.tprintf(", %s.element(%d, {{}})", b.attach, target))
			return
		}
		if fn, ok := b.components[name];
		   ok &&
		   b.names[name] == 1 &&
		   !b.expanding[name] &&
		   fn.root != nil &&
		   template_position(b, fn.root, parent, parent_tag) &&
		   b.instances < 256 {
			b.expanding[name] = true
			setup := template_instance(b, fn, parent)
			b.expanding[name] = false
			jsx_emit(p, ", ")
			use_helper(p, .Factory)
			jsx_emit(p, fmt.tprintf("(%s, ", setup))
			emit_attributes(p, v.opening_element, true)
			emit_children(p, v.children[:])
			jsx_emit(p, ")")
			return
		}
	case ^k.JSXExpressionContainer:
		if text, known := literal_child_text(v.expression);
		   known && template_text_allowed(text, parent_tag) {
			html_text(&b.html, text)
			return
		}
		if _, empty := v.expression^.(^k.JSXEmptyExpression); empty {
			return
		}
	case ^k.JSXSpreadChild:
	}
	target := len(b.targets)
	local := b.next_local
	b.next_local += 1
	append(&b.targets, Template_Target{"", parent, b.instance, local})
	fmt.sbprintf(&b.html, "<!--saba:%d:start-->", local)
	// A <Status> shows its <Loading> branch until its data arrives. Served in
	// the range, that branch is the first paint, and the range's first write
	// replaces it with the same branch built by the runtime.
	if element, is_element := child.(^k.JSXElement); is_element {
		if loading := status_loading(b, element); loading != nil &&
		   static_markup(b, loading.children[:], parent_tag, false, 0) {
			static_markup(b, loading.children[:], parent_tag, true, 0)
		}
	}
	fmt.sbprintf(&b.html, "<!--saba:%d:end-->", local)
	jsx_emit(p, fmt.tprintf(", %s.range(%d, ", b.attach, target))
	switch v in child {
	case ^k.JSXElement:
		emit_element(p, v, true)
	case ^k.JSXExpressionContainer:
		expr := v.expression
		if spread, ok := expr^.(^k.SpreadElement); ok {
			expr = spread.argument
		}
		emit_binding(p, prepare_hole(p, expr))
	case ^k.JSXSpreadChild:
		emit_binding(p, prepare_hole(p, v.expression))
	case ^k.JSXText:
		jsx_quoted(p, jsx_decode_text(p, jsx_clean_text(p.source[v.loc.start:v.loc.end])))
	case ^k.JSXFragment:
	}
	jsx_emit(p, ")")
}

// The <Loading> branch of a <Status> element, when both are the runtime's.
status_loading :: proc(b: ^Template_Build, el: ^k.JSXElement) -> ^k.JSXElement {
	if !b.status_branches || tag_of(el) != "Status" {
		return nil
	}
	for child in el.children {
		if branch, ok := child.(^k.JSXElement); ok && tag_of(branch) == "Loading" {
			return branch
		}
	}
	return nil
}

// Markup that needs no code: plain elements with quoted attributes and literal
// text, in positions the HTML parser keeps. The first pass only checks, so a
// branch is written whole or not at all. Links, forms and buttons are left
// out: their parser rules depend on ancestors this markup does not track.
static_markup :: proc(b: ^Template_Build, children: []k.JSXChild, parent_tag: string, write: bool, depth: int) -> bool {
	if depth > JSX_DEPTH_MAX {
		return false
	}
	for child in children {
		switch v in child {
		case ^k.JSXText:
			text, decoded := jsx_try_decode(b.p, jsx_clean_text(b.p.source[v.loc.start:v.loc.end], context.temp_allocator))
			if !decoded || !template_text_allowed(text, parent_tag) {
				return false
			}
			if write {
				html_text(&b.html, text)
			}
		case ^k.JSXExpressionContainer:
			if _, empty := v.expression^.(^k.JSXEmptyExpression); empty {
				continue
			}
			text, known := literal_child_text(v.expression)
			if !known || !template_text_allowed(text, parent_tag) {
				return false
			}
			if write {
				html_text(&b.html, text)
			}
		case ^k.JSXFragment:
			if !static_markup(b, v.children[:], parent_tag, write, depth + 1) {
				return false
			}
		case ^k.JSXElement:
			tag := tag_of(v)
			if tag == "a" || tag == "form" || tag == "button" || !template_intrinsic(v, parent_tag) {
				return false
			}
			for item in v.opening_element.attributes {
				attr, plain := item.(k.JSXAttribute)
				if !plain {
					return false
				}
				if _, named := attr.name.(k.JSXIdentifier); !named {
					return false
				}
				if value, present := attr.value.?; present {
					if _, literal := value^.(^k.StringLiteral); !literal {
						return false
					}
				}
			}
			if write {
				fmt.sbprintf(&b.html, "<%s", tag)
				write_static_attributes(b, v.opening_element.attributes[:])
				strings.write_byte(&b.html, '>')
			}
			if !static_markup(b, v.children[:], tag, write, depth + 1) {
				return false
			}
			if write && tag != "br" && tag != "input" && tag != "img" {
				fmt.sbprintf(&b.html, "</%s>", tag)
			}
		case ^k.JSXSpreadChild:
			return false
		}
	}
	return true
}

// Use only values whose JavaScript child normalization can be reproduced
// without evaluating application code or approximating number formatting.
literal_child_text :: proc(expr: ^k.Expression) -> (string, bool) {
	if expr == nil {
		return "", false
	}
	#partial switch v in expr^ {
	case ^k.ParenthesizedExpression:
		return literal_child_text(v.expression)
	case ^k.StringLiteral:
		return v.value, true
	case ^k.NullLiteral, ^k.BooleanLiteral:
		return "", true
	case ^k.NumericLiteral:
		if v.value >= 0 && v.value <= 9007199254740991 && f64(i64(v.value)) == v.value {
			return fmt.tprintf("%d", i64(v.value)), true
		}
	}
	return "", false
}

// Where saba/actions is linked from, and where its actions answer.
ACTIONS_MODULE_URL :: "/__saba/actions.js"
ACTIONS_PATH :: "/__saba/actions/"

// The action a form posts to: its action attribute names an import from
// saba/actions.
form_action :: proc(b: ^Template_Build, el: ^k.JSXElement) -> (string, bool) {
	for item in el.opening_element.attributes {
		attr, plain := item.(k.JSXAttribute)
		if !plain {
			continue
		}
		name, named := attr.name.(k.JSXIdentifier)
		value, present := attr.value.?
		if !named || name.name != "action" || !present {
			continue
		}
		container, is_container := value^.(^k.JSXExpressionContainer)
		if !is_container {
			return "", false
		}
		id, is_id := container.expression^.(^k.Identifier)
		if !is_id {
			return "", false
		}
		imported, found := b.actions[id.name]
		return imported, found
	}
	return "", false
}

// <Page /> in a layout: two comments the page's nodes go between. Any page may
// go there, so it stands where the HTML parser keeps every root a page can
// have: in a block element, outside a form, a link or a button.
page_outlet :: proc(b: ^Template_Build, el: ^k.JSXElement, parent: int) {
	p := b.p
	p.position = int(el.loc.start)
	if len(el.opening_element.attributes) > 0 {
		jsx_fail(p, "<Page /> takes no attributes: it is where the layout's page goes")
		return
	}
	for child in el.children {
		if text, is_text := child.(^k.JSXText); is_text && strings.trim_space(p.source[text.loc.start:text.loc.end]) == "" {
			continue
		}
		jsx_fail(p, "<Page /> takes no children: it is where the layout's page goes")
		return
	}
	placed := false
	switch b.targets[parent].tag {
	case "main", "div", "section", "article", "aside", "header", "footer", "nav":
		placed = true
	}
	for i := parent; i >= 0; i = b.targets[i].parent {
		switch b.targets[i].tag {
		case "form", "a", "button":
			placed = false
		}
	}
	if !placed {
		jsx_fail(p, "<Page /> goes in a block element such as main or div, outside any form, link or button")
		return
	}
	strings.write_string(&b.html, "<!--saba-page-->")
	b.outlet = strings.builder_len(b.html)
	b.outlets += 1
	strings.write_string(&b.html, "<!--/saba-page-->")
}

// <FieldError name="title"/> from the runtime, written as the slot it renders
// so a page sent again without script can show the message in it. Only a
// literal name (or none, for the form's own message) and no children.
field_error_slot :: proc(b: ^Template_Build, el: ^k.JSXElement, parent_tag: string) -> (string, bool) {
	if b.field_error == "" || tag_of(el) != b.field_error || len(el.children) > 0 {
		return "", false
	}
	switch parent_tag {
	case "ul", "ol", "table", "thead", "tbody", "tfoot", "tr":
		return "", false
	}
	slot := ""
	for item in el.opening_element.attributes {
		attr, plain := item.(k.JSXAttribute)
		if !plain {
			return "", false
		}
		name, named := attr.name.(k.JSXIdentifier)
		value, present := attr.value.?
		if !named || name.name != "name" || !present {
			return "", false
		}
		literal, is_literal := value^.(^k.StringLiteral)
		if !is_literal {
			return "", false
		}
		slot = literal.value
	}
	return slot, true
}

@(private)
javascript_name :: proc(name: string) -> bool {
	if name == "" {
		return false
	}
	for c, i in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '_', '$':
		case '0' ..= '9':
			if i == 0 {
				return false
			}
		case:
			return false
		}
	}
	return true
}
