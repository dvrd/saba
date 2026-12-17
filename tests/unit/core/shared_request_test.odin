package saba_core

import "core:testing"

// A handler compares the method as an enum. The token as sent stays beside it,
// which a method nobody registered needs.
@(test)
a_request_carries_its_method_and_authority_in_the_shared_type :: proc(t: ^testing.T) {
	storage: [8]Header
	request, status := parse_request("PATCH /items/1?a=b HTTP/1.1\r\nHost: app.example\r\n\r\n", storage[:])
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, request.http.method, HTTP_Method.PATCH)
	testing.expect_value(t, request.http.method_text, "PATCH")
	testing.expect_value(t, request.http.path, "/items/1")
	testing.expect_value(t, request.http.query, "a=b")
	testing.expect_value(t, request.http.authority, "app.example")

	request, status = parse_request("M-SEARCH /items/1 HTTP/1.1\r\nHost: app.example\r\n\r\n", storage[:])
	testing.expect_value(t, status, HTTP_Status.None)
	testing.expect_value(t, request.method, HTTP_Method.Unknown)
	testing.expect_value(t, request.method_text, "M-SEARCH")
	testing.expect(t, !match_route(&request, .GET, "/items/:id"))
	testing.expect_value(t, event_method(&request), "OTHER")
}

@(test)
a_malformed_request_keeps_its_method_for_its_event :: proc(t: ^testing.T) {
	storage: [8]Header
	request, status := parse_request("POST / HTTP/1.1\r\n\r\n", storage[:])
	testing.expect_value(t, status, HTTP_Status.Bad_Request)
	testing.expect_value(t, event_method(&request), "POST")

	never_arrived: Request
	testing.expect_value(t, event_method(&never_arrived), "OTHER")
}
