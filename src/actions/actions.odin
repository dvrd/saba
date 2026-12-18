// Typed server actions: an Odin procedure a page calls like a local function.
//
//	Rename  :: struct {id: string, title: string}
//	Renamed :: struct {revision: i64}
//
//	rename :: proc(call: ^actions.Call, input: Rename) -> actions.Outcome(Renamed) {
//		if input.title == "" do return actions.invalid("title", "Give the item a title")
//		return Renamed{revision = 4}
//	}
//
//	config.actions = {list = {actions.action("renameItem", rename, lane = &app.lane)}}
//
// The page imports `renameItem` from "saba/actions" and gets the same results
// as saba/http: ok with the output, rejected with the code and field errors,
// offline, timeout or cancelled.
package saba_actions

import async "shared:async"
import core "../core"
import "core:encoding/json"
import "core:mem"

// What an action answers instead of its output. status is 4xx or 5xx; code is
// a short machine name the page can switch on, such as "invalid" or
// "not_found"; message is for a person and may be empty. Each field error names
// an input field by its JSON name ("address.city" inside a nested struct).
Rejected :: struct {
	status:  core.HTTP_Status,
	code:    string,
	message: string,
	fields:  []Field_Error,
}

Field_Error :: struct {
	field, message: string,
}

Outcome :: union($T: typeid) {
	T,
	Rejected,
}

// One field's input is not acceptable: 422 with code "invalid".
invalid :: proc(field, message: string, allocator := context.allocator) -> Rejected {
	fields := make([]Field_Error, 1, allocator)
	fields[0] = {field, message}
	return {status = .Unprocessable_Content, code = "invalid", fields = fields}
}

reject :: proc(status: core.HTTP_Status, code: string, message := "") -> Rejected {
	return {status = status, code = code, message = message}
}

// Lent to an action for one call. data is Actions.data. caller is what
// Actions.identify answered for the request, or "" when the application has no
// identify. Allocate the output with allocator: Saba frees it once the answer
// is sent, and an action on a lane has no request to borrow from.
Call :: struct {
	data:      rawptr,
	caller:    string,
	allocator: mem.Allocator,
}

// An action as Saba keeps it: its procedure with the types erased, and those
// types as values, checked when the server starts. Make one with action.
Action :: struct {
	name:          string,
	input, output: typeid,
	lane:          ^async.Offload_Pool,
	run:           rawptr,
	invoke:        proc(run: rawptr, call: ^Call, input, output: rawptr) -> (Rejected, bool),
	// Decodes a JSON document into a new input value held by allocator.
	decode:        proc(document: []u8, allocator: mem.Allocator, flags: json.Unmarshal_Flags) -> (rawptr, json.Unmarshal_Error),
}

// name is the action's export from "saba/actions" and the last segment of its
// URL, /__saba/actions/<name>: a JavaScript identifier. Without a lane the
// action runs on a server worker and must not block. With one it runs on that
// offload pool, which must outlive the server, and may block.
action :: proc(
	name: string,
	run: proc(call: ^Call, input: $I) -> Outcome($O),
	lane: ^async.Offload_Pool = nil,
) -> Action {
	invoke :: proc(run: rawptr, call: ^Call, input, output: rawptr) -> (Rejected, bool) {
		typed := transmute(proc(call: ^Call, input: I) -> Outcome(O))run
		switch answer in typed(call, (cast(^I)input)^) {
		case O:
			(cast(^O)output)^ = answer
			return {}, true
		case Rejected:
			return answer, false
		}
		// An action that returns neither has a fault, not an answer.
		return {status = .Internal_Server_Error, code = "no_outcome"}, false
	}
	decode :: proc(document: []u8, allocator: mem.Allocator, flags: json.Unmarshal_Flags) -> (rawptr, json.Unmarshal_Error) {
		value, failure := new(I, allocator)
		if failure != nil {
			return nil, .Out_Of_Memory
		}
		return value, json.unmarshal(document, value, allocator = allocator, flags = flags)
	}
	return {name = name, input = I, output = O, lane = lane, run = transmute(rawptr)run, invoke = invoke, decode = decode}
}

// The application's actions, given to the server.
Actions :: struct {
	list:       []Action,
	// Passed to every action as Call.data.
	data:       rawptr,
	// Runs on the worker before each action. ok false answers 401 with code
	// "signed_out" and the action does not run. caller is copied into the call.
	identify:   proc(data: rawptr, request: ^core.Request) -> (caller: string, ok: bool),
	// When set, the server writes TypeScript declarations for "saba/actions"
	// to this path as it starts, for editors and tsc. Usually set only in
	// development, inside the source tree.
	types_file: string,
}

ACTIONS_PATH :: "/__saba/actions/"
