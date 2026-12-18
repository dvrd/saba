package saba_actions

import async "shared:async"
import core "../core"
import offload "../offload"
import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

JSON_HEADERS := [2]core.Header{{"Content-Type", "application/json"}, {"Cache-Control", "no-store"}}
ALLOW_POST := [1]core.Header{{"Allow", "POST"}}

// The action a request names, run and answered. A call from script (the
// Saba-Action header, as saba/actions sends) or with a JSON body is answered
// in JSON: 200 with the output, or the rejection's status with {"error":
// code, "message", "fields"}. A form the browser sent itself, which happens
// only when no script ran, is answered as a browser expects: 303 back to the
// page on success, or that page again with the values and messages written
// in (see fill_page). matched is false for a path outside /__saba/actions/.
serve_action :: proc(
	request: ^core.Request,
	actions: ^Actions,
	page: Page_Renderer = {},
) -> (
	response: core.Response,
	matched: bool,
) {
	if !strings.has_prefix(request.path, ACTIONS_PATH) {
		return {}, false
	}
	name := request.path[len(ACTIONS_PATH):]
	found := -1
	for a, i in actions.list {
		if a.name == name {
			found = i
			break
		}
	}
	if found < 0 {
		return answer_rejected(request, reject(.Not_Found, "no_action")), true
	}
	if request.method != .POST {
		return {status = .Method_Not_Allowed, headers = ALLOW_POST[:]}, true
	}
	action := actions.list[found]
	native := native_form(request)
	caller := ""
	if actions.identify != nil {
		who, known := actions.identify(actions.data, request)
		if !known {
			return answer(request, action.name, native, page, reject(.Unauthorized, "signed_out")), true
		}
		caller = who
	}
	if action.lane != nil {
		return offloaded(request, action, actions.data, caller, native, page), true
	}
	call := Call{actions.data, caller, request.allocator}
	input, refused, decoded := decode_input(request, action, request.allocator)
	if !decoded {
		return answer(request, action.name, native, page, refused), true
	}
	output, failure := alloc_value(action.output, request.allocator)
	if failure != nil {
		return {status = .Internal_Server_Error}, true
	}
	refused, decoded = run_action(action, &call, input, output)
	if !decoded {
		return answer(request, action.name, native, page, refused), true
	}
	if native {
		return see_other(request, request.allocator), true
	}
	status, body := encode_output(action, output, request.allocator)
	return {status = status, headers = JSON_HEADERS[:], body = body}, true
}

// A form the browser posted without script: urlencoded and without the
// header saba/actions sends.
native_form :: proc(request: ^core.Request) -> bool {
	content_type := core.header_value(request, "Content-Type")
	if separator := strings.index_byte(content_type, ';'); separator >= 0 {
		content_type = content_type[:separator]
	}
	return core.header_value(request, "Saba-Action") == "" &&
		strings.equal_fold(strings.trim_space(content_type), "application/x-www-form-urlencoded")
}

// The path and query of a Referer on this request's own origin, or "".
same_origin_referer :: proc(request: ^core.Request) -> string {
	referer := core.header_value(request, "Referer")
	scheme_end := strings.index(referer, "://")
	if scheme_end < 0 {
		return ""
	}
	rest := referer[scheme_end + 3:]
	slash := strings.index_byte(rest, '/')
	if slash < 0 {
		return ""
	}
	host := request.authority
	if host == "" {
		host = core.header_value(request, "Host")
	}
	if host == "" || !strings.equal_fold(rest[:slash], host) {
		return ""
	}
	path := rest[slash:]
	if hash := strings.index_byte(path, '#'); hash >= 0 {
		path = path[:hash]
	}
	return path if local_path(path) else ""
}

// The page a native form was on. A refused form's page is sent again from
// the action's own address, so its form names the page in from=; otherwise
// the Referer says, when it is this origin's.
form_page :: proc(request: ^core.Request) -> string {
	query := request.query
	for len(query) > 0 {
		pair := query
		if amp := strings.index_byte(query, '&'); amp >= 0 {
			pair, query = query[:amp], query[amp + 1:]
		} else {
			query = ""
		}
		if !strings.has_prefix(pair, "from=") {
			continue
		}
		path, decoded := form_decode(pair[len("from="):], request.allocator)
		if decoded && local_path(path) {
			return path
		}
		break
	}
	return same_origin_referer(request)
}

// A path on this origin that a Location header may name. Browsers drop tabs
// and newlines from a URL and read a backslash as a slash, so any of them
// could turn "/\t/host" into another origin's "//host".
@(private)
local_path :: proc(path: string) -> bool {
	if !strings.has_prefix(path, "/") || strings.has_prefix(path, "//") {
		return false
	}
	for c in transmute([]u8)path {
		if c < 0x20 || c == 0x7f || c == '\\' {
			return false
		}
	}
	return true
}

// The browser goes back to the page the form was on, which now shows the
// change; "/" when the request did not say which page that was.
@(private)
see_other :: proc(request: ^core.Request, allocator: mem.Allocator) -> core.Response {
	location := form_page(request)
	if location == "" {
		location = "/"
	}
	headers := make([]core.Header, 2, allocator)
	headers[0] = {"Location", strings.clone(location, allocator)}
	headers[1] = {"Cache-Control", "no-store"}
	return {status = .See_Other, headers = headers}
}

@(private)
answer :: proc(request: ^core.Request, action_name: string, native: bool, page: Page_Renderer, r: Rejected) -> core.Response {
	if native {
		if response, shown := page_again(request, action_name, page, r, request.allocator); shown {
			return response
		}
	}
	return answer_rejected(request, r)
}

// The refused form's page with the values and messages written in, under the
// rejection's status. False when the page cannot be found or shown, and the
// rejection is answered in JSON instead.
@(private)
page_again :: proc(
	request: ^core.Request,
	action_name: string,
	page: Page_Renderer,
	r: Rejected,
	allocator: mem.Allocator,
) -> (
	core.Response,
	bool,
) {
	from := form_page(request)
	if page.render == nil || from == "" {
		return {}, false
	}
	path := from
	if query := strings.index_byte(path, '?'); query >= 0 {
		path = path[:query]
	}
	document, found := page.render(page.data, request, path, allocator)
	if !found {
		return {}, false
	}
	filled, filled_ok := fill_page(string(document), action_name, from, string(request.body), r, allocator)
	if !filled_ok {
		return {}, false
	}
	headers := make([]core.Header, 2, allocator)
	headers[0] = {"Content-Type", "text/html; charset=utf-8"}
	headers[1] = {"Cache-Control", "no-store"}
	return {status = rejected_status(r), headers = headers, body = transmute([]u8)filled}, true
}

// Decodes the body into a new value of the input type, held by allocator.
decode_input :: proc(
	request: ^core.Request,
	action: Action,
	allocator: mem.Allocator,
) -> (
	value: rawptr,
	refused: Rejected,
	ok: bool,
) {
	content_type := core.header_value(request, "Content-Type")
	if separator := strings.index_byte(content_type, ';'); separator >= 0 {
		content_type = content_type[:separator]
	}
	content_type = strings.trim_space(content_type)
	document := request.body
	switch {
	case strings.equal_fold(content_type, "application/json"):
	case strings.equal_fold(content_type, "application/x-www-form-urlencoded"):
		text, errors, readable := form_json(string(request.body), action.input, allocator)
		if !readable {
			return nil, reject(.Bad_Request, "unreadable_form"), false
		}
		if len(errors) > 0 {
			return nil, {status = .Unprocessable_Content, code = "invalid", fields = errors}, false
		}
		document = transmute([]u8)text
	case:
		return nil, reject(.Unsupported_Media_Type, "unsupported_content_type"), false
	}
	storage, err := action.decode(document, allocator, {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap})
	switch e in err {
	case nil:
		return storage, {}, true
	case json.Unknown_Field_Error:
		return nil, invalid(e.field, "Unknown field", allocator), false
	case json.Unsupported_Type_Error:
		if e.field != "" {
			return nil, invalid(e.field, "Wrong type of value", allocator), false
		}
	case json.Error, json.Unmarshal_Data_Error:
	}
	if err == .Out_Of_Memory {
		return nil, reject(.Internal_Server_Error, "out_of_memory"), false
	}
	return nil, reject(.Bad_Request, "unreadable_json"), false
}

@(private)
alloc_value :: proc(id: typeid, allocator: mem.Allocator) -> (rawptr, mem.Allocator_Error) {
	info := type_info_of(id)
	return mem.alloc(info.size, info.align, allocator)
}

// Runs the action with the call's allocator as context.allocator.
@(private)
run_action :: proc(action: Action, call: ^Call, input, output: rawptr) -> (Rejected, bool) {
	context.allocator = call.allocator
	return action.invoke(action.run, call, input, output)
}

@(private)
encode_output :: proc(action: Action, output: rawptr, allocator: mem.Allocator) -> (core.HTTP_Status, []u8) {
	body, err := json.marshal(any{output, action.output}, {use_enum_names = true}, allocator)
	if err != nil {
		failure := reject(.Internal_Server_Error, "unencodable_output")
		return failure.status, encode_rejected(failure, allocator)
	}
	return .OK, body
}

// An action can only refuse with a client or server error.
@(private)
rejected_status :: proc(r: Rejected) -> core.HTTP_Status {
	if int(r.status) < 400 || int(r.status) > 599 {
		return .Internal_Server_Error
	}
	return r.status
}

answer_rejected :: proc(request: ^core.Request, r: Rejected) -> core.Response {
	return {status = rejected_status(r), headers = JSON_HEADERS[:], body = encode_rejected(r, request.allocator)}
}

// {"error": code, "message": message, "fields": {field: message}}, the shape
// saba/http reads a rejection's code and fields from.
encode_rejected :: proc(r: Rejected, allocator: mem.Allocator) -> []u8 {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"error":`)
	write_json_string(&b, r.code)
	if r.message != "" {
		strings.write_string(&b, `,"message":`)
		write_json_string(&b, r.message)
	}
	if len(r.fields) > 0 {
		strings.write_string(&b, `,"fields":{`)
		for field, i in r.fields {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			write_json_string(&b, field.field)
			strings.write_byte(&b, ':')
			write_json_string(&b, field.message)
		}
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, '}')
	return b.buf[:]
}

// A call on a lane owns everything it uses: an arena for the input, the
// caller, the output, the answer and, for a native form, what showing its
// page again reads from the request. The arena goes when the job is dropped.
@(private)
Job :: struct {
	arena:    virtual.Arena,
	action:   Action,
	call:     Call,
	input:    rawptr,
	output:   rawptr,
	status:   core.HTTP_Status,
	body:     []u8,
	refused:  Rejected,
	answered: bool,
	native:   bool,
	page:     Page_Renderer,
	request:  core.Request,
}

@(private)
offloaded :: proc(
	request: ^core.Request,
	action: Action,
	data: rawptr,
	caller: string,
	native: bool,
	page: Page_Renderer,
) -> core.Response {
	job, failure := new(Job, runtime.heap_allocator())
	if failure != nil {
		return {status = .Service_Unavailable}
	}
	if virtual.arena_init_growing(&job.arena) != nil {
		free(job, runtime.heap_allocator())
		return {status = .Service_Unavailable}
	}
	arena := virtual.arena_allocator(&job.arena)
	job.action = action
	job.call = Call{data, strings.clone(caller, arena), arena}
	input, refused, decoded := decode_input(request, action, arena)
	if !decoded {
		response := answer(request, action.name, native, page, refused)
		job_drop(job)
		return response
	}
	output, output_failure := alloc_value(action.output, arena)
	if output_failure != nil {
		job_drop(job)
		return {status = .Service_Unavailable}
	}
	job.input, job.output, job.native, job.page = input, output, native, page
	if native {
		// The page is shown again on the connection's owner, after the request
		// itself is gone.
		headers := make([]core.Header, len(request.headers), arena)
		for header, i in request.headers {
			headers[i] = {strings.clone(header.name, arena), strings.clone(header.value, arena)}
		}
		job.request.method = .POST
		job.request.path = strings.clone(request.path, arena)
		job.request.authority = strings.clone(request.authority, arena)
		job.request.query = strings.clone(request.query, arena)
		job.request.headers = headers
		job.request.body = slice.clone(request.body, arena)
	}
	work := async.Offload_Work{data = job, run = job_run, drop = job_drop}
	response, submitted := offload.response(action.lane, &work, job_build)
	if !submitted {
		job_drop(job)
		return {status = .Service_Unavailable}
	}
	return response
}

@(private)
job_run :: proc(data: rawptr, _: async.Offload_Work_Context) -> bool {
	job := cast(^Job)data
	job.refused, job.answered = run_action(job.action, &job.call, job.input, job.output)
	if job.answered && !job.native {
		job.status, job.body = encode_output(job.action, job.output, job.call.allocator)
	}
	return true
}

@(private)
job_build :: proc(data: rawptr, allocator: mem.Allocator) -> (core.Response, bool) {
	job := cast(^Job)data
	if job.native {
		job.request.allocator = allocator
		if job.answered {
			return see_other(&job.request, allocator), true
		}
		if response, shown := page_again(&job.request, job.action.name, job.page, job.refused, allocator); shown {
			return response, true
		}
	}
	if !job.answered {
		return {
				status = rejected_status(job.refused),
				headers = JSON_HEADERS[:],
				body = encode_rejected(job.refused, allocator),
			},
			true
	}
	body, failure := slice.clone(job.body, allocator)
	if failure != nil {
		return {}, false
	}
	return {status = job.status, headers = JSON_HEADERS[:], body = body}, true
}

@(private)
job_drop :: proc(data: rawptr) {
	job := cast(^Job)data
	virtual.arena_destroy(&job.arena)
	free(job, runtime.heap_allocator())
}
