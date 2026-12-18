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

// The action a request names, run and answered in JSON: 200 with the output,
// or the rejection's status with {"error": code, "message", "fields"}. matched
// is false for a path outside /__saba/actions/.
serve_action :: proc(request: ^core.Request, actions: ^Actions) -> (response: core.Response, matched: bool) {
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
	caller := ""
	if actions.identify != nil {
		who, known := actions.identify(actions.data, request)
		if !known {
			return answer_rejected(request, reject(.Unauthorized, "signed_out")), true
		}
		caller = who
	}
	if action.lane == nil {
		call := Call{actions.data, caller, request.allocator}
		input, refused, decoded := decode_input(request, action, request.allocator)
		if !decoded {
			return answer_rejected(request, refused), true
		}
		output, failure := alloc_value(action.output, request.allocator)
		if failure != nil {
			return {status = .Internal_Server_Error}, true
		}
		status, body := run_and_encode(action, &call, input, output, request.allocator)
		return {status = status, headers = JSON_HEADERS[:], body = body}, true
	}
	return offloaded(request, action, actions.data, caller), true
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

// Runs the action and encodes its answer with allocator.
@(private)
run_and_encode :: proc(
	action: Action,
	call: ^Call,
	input, output: rawptr,
	allocator: mem.Allocator,
) -> (
	core.HTTP_Status,
	[]u8,
) {
	context.allocator = call.allocator
	refused, answered := action.invoke(action.run, call, input, output)
	if !answered {
		return rejected_status(refused), encode_rejected(refused, allocator)
	}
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
// caller, the output and the encoded answer, freed when the job is dropped.
@(private)
Job :: struct {
	arena:   virtual.Arena,
	action:  Action,
	call:    Call,
	input:   rawptr,
	output:  rawptr,
	status:  core.HTTP_Status,
	body:    []u8,
	refused: Rejected,
	decoded: bool,
}

@(private)
offloaded :: proc(request: ^core.Request, action: Action, data: rawptr, caller: string) -> core.Response {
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
	job.input, job.refused, job.decoded = decode_input(request, action, arena)
	if !job.decoded {
		response := answer_rejected(request, job.refused)
		job_drop(job)
		return response
	}
	output, output_failure := alloc_value(action.output, arena)
	if output_failure != nil {
		job_drop(job)
		return {status = .Service_Unavailable}
	}
	job.output = output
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
	job.status, job.body = run_and_encode(job.action, &job.call, job.input, job.output, job.call.allocator)
	return true
}

@(private)
job_build :: proc(data: rawptr, allocator: mem.Allocator) -> (core.Response, bool) {
	job := cast(^Job)data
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
