package saba_core

import http3 "shared:async/http/v3"
import rt "base:runtime"
import "core:testing"

Http3_Early_Data_Policy_State :: struct {
	calls:           int,
	saw_early_data:  bool,
	allow:           bool,
}

http3_early_data_test_policy :: proc(data: rawptr, request: ^Request) -> bool {
	state := cast(^Http3_Early_Data_Policy_State)data
	state.calls += 1
	state.saw_early_data = request.early_data

	return state.allow
}

@(test)
http3_early_data_admission :: proc(t: ^testing.T) {
	owner: Http3
	testing.expect(t, !http3_allow_early(rawptr(&owner), nil))

	policy_state := Http3_Early_Data_Policy_State{}
	owner.config.early_request_policy = http3_early_data_test_policy
	owner.config.early_request_data = &policy_state

	request_state, alloc_error := new(Http3_Request, rt.heap_allocator())
	assert(alloc_error == nil)
	defer free(request_state, rt.heap_allocator())
	request_state.failed = true
	wire := http3.Server_Request{user_data = request_state}

	testing.expect(t, !http3_allow_early(rawptr(&owner), &wire))
	testing.expect_value(t, policy_state.calls, 0)

	request_state.failed = false
	request_state.connection.request.early_data = true
	policy_state.allow = true
	testing.expect(t, http3_allow_early(rawptr(&owner), &wire))
	testing.expect_value(t, policy_state.calls, 1)
	testing.expect(t, policy_state.saw_early_data)

	policy_state.allow = false
	testing.expect(t, !http3_allow_early(rawptr(&owner), &wire))
	testing.expect_value(t, policy_state.calls, 2)
}
