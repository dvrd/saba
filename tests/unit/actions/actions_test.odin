package saba_actions

import core "../core"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

Size :: enum {
	Small,
	Large,
}
Line :: struct {
	sku:    string,
	amount: int,
}
Address :: struct {
	city: string `json:"city"`,
}
Order :: struct {
	title:   string,
	count:   int,
	urgent:  bool,
	size:    Size,
	note:    Maybe(string),
	tags:    []string,
	lines:   []Line,
	address: Address `json:"ship_to"`,
	secret:  string `json:"-"`,
}
Placed :: struct {
	id:      i64,
	summary: string `json:"summary,omitempty"`,
	size:    Size,
}

place :: proc(call: ^Call, input: Order) -> Outcome(Placed) {
	if input.title == "" {
		return invalid("title", "Give the order a title")
	}
	if input.count > 100 {
		return reject(.Conflict, "too_many", "That is more than we hold")
	}
	summary := strings.concatenate({call.caller, ":", input.title, ":", input.address.city}, call.allocator)
	return Placed{id = 7, summary = summary, size = input.size}
}

Echo :: struct {
	value: string,
}
echo :: proc(_: ^Call, input: Echo) -> Outcome(Echo) {
	return input
}

@(test)
action_types_are_checked_when_the_server_starts :: proc(t: ^testing.T) {
	_, accepted := check_actions({action("placeOrder", place), action("echo", echo)})
	testing.expect(t, accepted)

	With_Map :: struct {
		values: map[string]int,
	}
	with_map :: proc(_: ^Call, _: With_Map) -> Outcome(Echo) {return Echo{}}
	With_Union :: struct {
		value: union {
			int,
			string,
		},
	}
	with_union :: proc(_: ^Call, _: With_Union) -> Outcome(Echo) {return Echo{}}
	With_Pointer :: struct {
		next: ^Echo,
	}
	with_pointer :: proc(_: ^Call, _: With_Pointer) -> Outcome(Echo) {return Echo{}}
	With_Anonymous :: struct {
		inner: struct {
			a: int,
		},
	}
	with_anonymous :: proc(_: ^Call, _: With_Anonymous) -> Outcome(Echo) {return Echo{}}
	for list, i in ([][]Action {
			{action("bad name", echo)},
			{action("default", echo)},
			{action("echo", echo), action("echo", echo)},
			{action("maps", with_map)},
			{action("unions", with_union)},
			{action("pointers", with_pointer)},
			{action("anonymous", with_anonymous)},
		}) {
		reason, ok := check_actions(list)
		testing.expectf(t, !ok, "list %d was accepted", i)
		testing.expectf(t, strings.contains(reason, list[len(list) - 1].name), "%q does not name the action", reason)
	}
}

@(test)
action_declarations_describe_inputs_and_outputs :: proc(t: ^testing.T) {
	text := declarations({action("placeOrder", place)}, context.temp_allocator)
	for want in ([]string {
			`declare module "saba/actions"`,
			`export interface Order {`,
			`"count": number;`,
			`"urgent": boolean;`,
			`"size": "Small" | "Large";`,
			`"note": string | null;`,
			`"tags": Array<string>;`,
			`"lines": Array<Line>;`,
			`"ship_to": Address;`,
			`export interface Line {`,
			`export interface Address {`,
			`"summary"?: string;`,
			`export const placeOrder: Action<Order, Placed>;`,
		}) {
		testing.expectf(t, strings.contains(text, want), "%q is missing from\n%s", want, text)
	}
	testing.expect(t, !strings.contains(text, "secret"))
	module := client_module({action("placeOrder", place)}, "/__saba/http.js", context.temp_allocator)
	testing.expect(t, strings.contains(module, `import { action } from "/__saba/http.js";`))
	testing.expect(t, strings.contains(module, `export const placeOrder = action("placeOrder");`))
}

@(test)
form_fields_decode_as_the_same_json :: proc(t: ^testing.T) {
	body := "title=Two+chairs%21&count=3&urgent=on&size=Large&note=&tags=a&tags=b&lines.0.sku=X&lines.0.amount=2&lines.1.sku=Y&lines.1.amount=5&ship_to.city=L%C3%BCbeck&submit=Send"
	document, errors, readable := form_json(body, Order, context.temp_allocator)
	testing.expect(t, readable && len(errors) == 0)
	order: Order
	err := json.unmarshal_string(document, &order, allocator = context.temp_allocator, flags = {.Disallow_Unknown_Fields})
	testing.expectf(t, err == nil, "%v for %s", err, document)
	testing.expect_value(t, order.title, "Two chairs!")
	testing.expect_value(t, order.count, 3)
	testing.expect(t, order.urgent)
	testing.expect_value(t, order.size, Size.Large)
	_, has_note := order.note.?
	testing.expect(t, !has_note)
	testing.expect(t, len(order.tags) == 2 && order.tags[1] == "b")
	testing.expect(t, len(order.lines) == 2 && order.lines[1].sku == "Y" && order.lines[1].amount == 5)
	testing.expect_value(t, order.address.city, "Lübeck")

	_, refused, _ := form_json("title=x&count=3.5&size=Huge&urgent=maybe", Order, context.temp_allocator)
	testing.expect_value(t, len(refused), 3)
	for want in ([]Field_Error{{"count", "Enter a whole number"}, {"urgent", "Choose yes or no"}, {"size", "Choose one of the options"}}) {
		found := false
		for e in refused {found ||= e == want}
		testing.expectf(t, found, "%v is missing from %v", want, refused)
	}
	_, _, malformed := form_json("title=%zz", Order, context.temp_allocator)
	testing.expect(t, !malformed)
}

@(private)
call_action :: proc(
	actions: ^Actions,
	method: core.HTTP_Method,
	path, content_type, body: string,
	allocator: mem.Allocator,
) -> (
	core.HTTP_Status,
	string,
) {
	request := core.Request {
		method    = method,
		path      = path,
		allocator = allocator,
		version   = "HTTP/1.1",
	}
	// Calls from script, as saba/actions sends them.
	headers := make([]core.Header, 2, allocator)
	headers[0] = {"Content-Type", content_type}
	headers[1] = {"Saba-Action", "1"}
	request.headers = headers
	request.body = transmute([]u8)body
	request.has_content_length = true
	response, matched := serve_action(&request, actions)
	if !matched {
		return .None, ""
	}
	return response.status, string(response.body)
}

@(test)
actions_answer_in_json_on_the_worker :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	identify :: proc(_: rawptr, request: ^core.Request) -> (string, bool) {
		who := core.header_value(request, "Content-Type")
		return "ada", who != "text/plain"
	}
	actions := Actions{list = {action("placeOrder", place)}, identify = identify}
	json_type :: "application/json"
	form_type :: "application/x-www-form-urlencoded"

	status, body := call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":"Desk","size":"Small","ship_to":{"city":"Oslo"}}`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.OK)
	testing.expect_value(t, body, `{"id":7,"summary":"ada:Desk:Oslo","size":"Small"}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", form_type, "title=Lamp&ship_to.city=Rome", allocator)
	testing.expect_value(t, status, core.HTTP_Status.OK)
	testing.expect_value(t, body, `{"id":7,"summary":"ada:Lamp:Rome","size":"Small"}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":""}`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unprocessable_Content)
	testing.expect_value(t, body, `{"error":"invalid","fields":{"title":"Give the order a title"}}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":"x","count":101}`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.Conflict)
	testing.expect_value(t, body, `{"error":"too_many","message":"That is more than we hold"}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":"x","colour":"red"}`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unprocessable_Content)
	testing.expect_value(t, body, `{"error":"invalid","fields":{"colour":"Unknown field"}}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":"x","count":"three"}`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unprocessable_Content)
	testing.expect(t, strings.contains(body, `"count"`))

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", json_type, `{"title":`, allocator)
	testing.expect_value(t, status, core.HTTP_Status.Bad_Request)
	testing.expect_value(t, body, `{"error":"unreadable_json"}`)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", form_type, "title=x&count=many", allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unprocessable_Content)
	testing.expect_value(t, body, `{"error":"invalid","fields":{"count":"Enter a whole number"}}`)

	status, _ = call_action(&actions, .POST, "/__saba/actions/placeOrder", "application/xml", "<order/>", allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unsupported_Media_Type)

	status, body = call_action(&actions, .POST, "/__saba/actions/placeOrder", "text/plain", "", allocator)
	testing.expect_value(t, status, core.HTTP_Status.Unauthorized)
	testing.expect_value(t, body, `{"error":"signed_out"}`)

	status, _ = call_action(&actions, .GET, "/__saba/actions/placeOrder", json_type, "", allocator)
	testing.expect_value(t, status, core.HTTP_Status.Method_Not_Allowed)

	status, body = call_action(&actions, .POST, "/__saba/actions/missing", json_type, "{}", allocator)
	testing.expect_value(t, status, core.HTTP_Status.Not_Found)
	testing.expect_value(t, body, `{"error":"no_action"}`)

	status, _ = call_action(&actions, .POST, "/__saba/other", json_type, "{}", allocator)
	testing.expect_value(t, status, core.HTTP_Status.None)
}

@(test)
rejected_answers_escape_their_text :: proc(t: ^testing.T) {
	body := encode_rejected({status = .Bad_Request, code = "a\"b", message = "</script>\n", fields = {{"x.y", "é"}}}, context.temp_allocator)
	testing.expect_value(t, string(body), `{"error":"a\"b","message":"\u003c/script>\n","fields":{"x.y":"é"}}`)
	value: struct {
		error, message: string,
	}
	testing.expect(t, json.unmarshal(body, &value, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, value.message, "</script>\n")
}

PAGE :: `<!doctype html><body><form data-saba-node="1" method="post" action="/__saba/actions/placeOrder" data-saba-form="placeOrder">` +
	`<input data-saba-node="2" name="title" value="old">` +
	`<output data-saba-node="3" data-saba-error="title" aria-live="polite"></output>` +
	`<input data-saba-node="4" type="password" name="secret">` +
	`<input data-saba-node="5" type="checkbox" name="urgent">` +
	`<input data-saba-node="6" name="count">` +
	`<output data-saba-node="7" data-saba-error="" aria-live="polite"></output>` +
	`</form><input name="title"></body>`

@(test)
a_refused_native_form_is_written_back_into_its_page :: proc(t: ^testing.T) {
	body := "title=%3Cb%3E%22x%22&secret=hunter2&urgent=on&count=many"
	refused := Rejected {
		status = .Unprocessable_Content,
		code   = "invalid",
		fields = {{"title", "Too <short>"}, {"count", "Enter a whole number"}},
	}
	filled, ok := fill_page(PAGE, "placeOrder", "/orders/new", body, refused, context.temp_allocator)
	testing.expect(t, ok)
	for want in ([]string {
			`<form data-saba-node="1" method="post" data-saba-form="placeOrder" action="/__saba/actions/placeOrder?from=%2Forders%2Fnew">`,
			`<input data-saba-node="2" name="title" value="&lt;b&gt;&quot;x&quot;" aria-invalid="true">`,
			`data-saba-error="title" aria-live="polite">Too &lt;short&gt;</output>`,
			`<input data-saba-node="4" type="password" name="secret">`,
			`<input data-saba-node="5" type="checkbox" name="urgent" checked="">`,
			`<input data-saba-node="6" name="count" value="many" aria-invalid="true">`,
			`data-saba-error="" aria-live="polite">Enter a whole number</output>`,
			`</form><input name="title"></body>`,
		}) {
		testing.expectf(t, strings.contains(filled, want), "%q is missing from\n%s", want, filled)
	}
	testing.expect(t, !strings.contains(filled, "hunter2"), "a password was written back")
	_, other := fill_page(PAGE, "deleteEverything", "/orders/new", body, refused, context.temp_allocator)
	testing.expect(t, !other)
	general, _ := fill_page(PAGE, "placeOrder", "/orders/new", "", reject(.Conflict, "too_many", "That is more than we hold"), context.temp_allocator)
	testing.expect(t, strings.contains(general, `data-saba-error="" aria-live="polite">That is more than we hold</output>`))
}

@(test)
a_native_form_is_answered_as_a_browser_expects :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	actions := Actions{list = {action("placeOrder", place)}}
	render :: proc(_: rawptr, request: ^core.Request, path: string, allocator: mem.Allocator) -> ([]u8, bool) {
		if path != "/orders/new" || core.header_value(request, "Cookie") != "session=1" {
			return nil, false
		}
		return transmute([]u8)strings.clone(PAGE, allocator), true
	}
	post :: proc(
		actions: ^Actions,
		body, referer: string,
		render: Page_Renderer,
		allocator: mem.Allocator,
		query := "",
	) -> core.Response {
		request := core.Request {
			method    = .POST,
			path      = "/__saba/actions/placeOrder",
			allocator = allocator,
		}
		request.authority = "shop.test"
		request.query = query
		headers := make([dynamic]core.Header, allocator)
		append(&headers, core.Header{"Content-Type", "application/x-www-form-urlencoded"}, core.Header{"Cookie", "session=1"})
		if referer != "" {
			append(&headers, core.Header{"Referer", referer})
		}
		request.headers = headers[:]
		request.body = transmute([]u8)body
		response, _ := serve_action(&request, actions, render)
		return response
	}
	page := Page_Renderer{nil, render}

	done := post(&actions, "title=Desk", "https://shop.test/orders/new?from=menu#top", page, allocator)
	testing.expect_value(t, done.status, core.HTTP_Status.See_Other)
	testing.expect_value(t, field_value(done, "Location"), "/orders/new?from=menu")
	home := post(&actions, "title=Desk", "https://elsewhere.test/orders/new", page, allocator)
	testing.expect_value(t, field_value(home, "Location"), "/")
	// Sent again from a refused page, whose address is the action's.
	named := post(&actions, "title=Desk", "https://shop.test/__saba/actions/placeOrder", page, allocator, "from=%2Forders%2Fnew")
	testing.expect_value(t, field_value(named, "Location"), "/orders/new")
	for from in ([]string{"from=%2F%2Fevil.test", "from=%2F%09%2Fevil.test", "from=%2F%5Cevil.test", "from=https%3A%2F%2Fevil.test"}) {
		escaped := post(&actions, "title=Desk", "", page, allocator, from)
		testing.expectf(t, field_value(escaped, "Location") == "/", "%s led to %q", from, field_value(escaped, "Location"))
	}

	again := post(&actions, "title=", "https://shop.test/orders/new", page, allocator)
	testing.expect_value(t, again.status, core.HTTP_Status.Unprocessable_Content)
	testing.expect_value(t, field_value(again, "Content-Type"), "text/html; charset=utf-8")
	testing.expect(t, strings.contains(string(again.body), `>Give the order a title</output>`))
	testing.expect(t, strings.contains(string(again.body), `action="/__saba/actions/placeOrder?from=%2Forders%2Fnew">`))
	decoded := post(&actions, "title=x&count=many", "https://shop.test/orders/new", page, allocator)
	testing.expect(t, strings.contains(string(decoded.body), `name="count" value="many" aria-invalid="true">`))

	// No page to show: the rejection is answered in JSON.
	unknown := post(&actions, "title=", "https://shop.test/elsewhere", page, allocator)
	testing.expect_value(t, field_value(unknown, "Content-Type"), "application/json")
	testing.expect_value(t, string(unknown.body), `{"error":"invalid","fields":{"title":"Give the order a title"}}`)
}

@(private)
field_value :: proc(response: core.Response, name: string) -> string {
	for header in response.headers {
		if strings.equal_fold(header.name, name) {
			return header.value
		}
	}
	return ""
}
