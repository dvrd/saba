package saba_core

import "core:strings"

// Cross-site request forgery protection from the headers browsers send on
// their own. A page on another site can make a browser send a POST, with its
// cookies, to this server; it cannot change Sec-Fetch-Site or Origin.
//
// GET, HEAD and OPTIONS pass: they must not change state. Otherwise:
//   - Sec-Fetch-Site same-origin or none (typed or bookmarked) passes.
//   - Any other Sec-Fetch-Site value is refused unless Origin is trusted.
//   - Without Sec-Fetch-Site (older browsers), an Origin whose host differs
//     from Host is refused unless trusted.
//   - A request with neither header did not come from a browser page, and
//     passes: curl, server-to-server calls and native clients.
//
// trusted_origins are exact origins such as "https://admin.example.com".
cross_origin_refused :: proc(request: ^Request, trusted_origins: []string) -> bool {
	#partial switch request.method {
	case .GET, .HEAD, .OPTIONS:
		return false
	}
	origin := header_value(request, "Origin")
	trusted :: proc(origin: string, list: []string) -> bool {
		for entry in list {
			if origin != "" && strings.equal_fold(origin, entry) {return true}
		}
		return false
	}
	switch site := header_value(request, "Sec-Fetch-Site"); site {
	case "same-origin", "none":
		return false
	case "":
	case:
		return !trusted(origin, trusted_origins)
	}
	if origin == "" || trusted(origin, trusted_origins) {
		return false
	}
	scheme_end := strings.index(origin, "://")
	if scheme_end < 0 {
		return true // "null" and other opaque origins
	}
	return !strings.equal_fold(origin[scheme_end + 3:], header_value(request, "Host"))
}

cross_origin_response :: proc(request: ^Request) -> Response {
	return make_response(
		request,
		.Forbidden,
		{{"Content-Type", "text/plain; charset=utf-8"}, {"Cache-Control", "no-store"}},
		transmute([]u8)string("Cross-origin request refused"),
	)
}
