package saba_core

import "core:testing"

@(test)
cross_site_writes_are_refused :: proc(t: ^testing.T) {
	trusted := []string{"https://admin.example.com"}
	cases := []struct {
		method:  string,
		headers: []Header,
		refused: bool,
	} {
		// Reads never change state.
		{"GET", {{"Sec-Fetch-Site", "cross-site"}, {"Origin", "https://evil.example"}}, false},
		{"HEAD", {{"Sec-Fetch-Site", "cross-site"}}, false},
		{"OPTIONS", {{"Sec-Fetch-Site", "cross-site"}}, false},
		// Browsers that send Sec-Fetch-Site.
		{"POST", {{"Sec-Fetch-Site", "same-origin"}, {"Host", "app.example.com"}}, false},
		{"POST", {{"Sec-Fetch-Site", "none"}}, false},
		{"POST", {{"Sec-Fetch-Site", "cross-site"}, {"Origin", "https://evil.example"}}, true},
		{"DELETE", {{"Sec-Fetch-Site", "same-site"}, {"Origin", "https://other.example.com"}}, true},
		{"PATCH", {{"Sec-Fetch-Site", "same-site"}, {"Origin", "https://admin.example.com"}}, false},
		// Older browsers: Origin against Host.
		{"POST", {{"Origin", "https://app.example.com"}, {"Host", "app.example.com"}}, false},
		{"POST", {{"Origin", "http://localhost:8080"}, {"Host", "localhost:8080"}}, false},
		{"POST", {{"Origin", "https://evil.example"}, {"Host", "app.example.com"}}, true},
		{"PUT", {{"Origin", "null"}, {"Host", "app.example.com"}}, true},
		{"POST", {{"Origin", "https://admin.example.com"}, {"Host", "app.example.com"}}, false},
		// Not from a browser page.
		{"POST", {{"Host", "app.example.com"}}, false},
	}
	for c, i in cases {
		request := Request{method = c.method, headers = c.headers}
		testing.expectf(t, cross_origin_refused(&request, trusted) == c.refused, "case %d: %s %v", i, c.method, c.headers)
	}
	request := Request{method = "POST", headers = {{"Sec-Fetch-Site", "cross-site"}}, allocator = context.allocator}
	response := cross_origin_response(&request)
	testing.expect_value(t, response.status, HTTP_Status.Forbidden)
}
