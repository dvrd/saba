package saba_core

import async "shared:async"
import "core:log"
import http1 "shared:async/http/v1"
import "core:strings"
import "core:encoding/json"
import "core:mem"

// Only the generic read_json uses these; a program that never instantiates
// it would otherwise fail -vet on unused imports.
_ :: json
_ :: log

// One request head (request line and fields, or an HTTP/2 header list): 16
// KiB on every protocol, async's default, so a head one protocol serves the
// others serve too.
REQUEST_HEADER_LIMIT :: async.H1_DEFAULT_HEAD_BYTES
REQUEST_HEADER_COUNT_LIMIT :: 128
REQUEST_BODY_LIMIT :: 4096

// Decode shared wire semantics, then attach Saba-owned routing/body state.
// The transport's smaller head limit remains independent of the codec limit.
parse_request :: proc(raw: string, storage: []Header) -> (Request, HTTP_Status) {
	length := http1.request_head_length(raw)
	if length > REQUEST_HEADER_LIMIT || (length < 0 && len(raw) >= REQUEST_HEADER_LIMIT) {
		return {}, .Request_Header_Fields_Too_Large
	}

	header_storage := storage[:min(len(storage), REQUEST_HEADER_COUNT_LIMIT)]
	head, status := http1.request_head_decode_framed(raw, header_storage)
	if status != .None {
		// A bad field does not hide the method: the request's event reports it.
		return {method = received_method(head.method), method_text = head.method}, status
	}

	headers := head.headers
	if head.authority != "" {
		for header in head.headers {
			if !strings.equal_fold(header.name, "Host") {
				continue
			}

			value := header.value
			for len(value) > 0 && (value[0] == ' ' || value[0] == '\t') {
				value = value[1:]
			}
			for len(value) > 0 && (value[len(value) - 1] == ' ' || value[len(value) - 1] == '\t') {
				value = value[:len(value) - 1]
			}
			if !strings.equal_fold(value, head.authority) {
				return {}, .Bad_Request
			}
		}

		header_count := 0
		has_host := false
		for header in head.headers {
			if strings.equal_fold(header.name, "Host") {
				if has_host {
					continue
				}
				header_storage[header_count] = {"Host", head.authority}
				has_host = true
			} else {
				header_storage[header_count] = header
			}
			header_count += 1
		}

		if !has_host {
			if header_count >= len(header_storage) {
				return {}, .Request_Header_Fields_Too_Large
			}
			header_storage[header_count] = {"Host", head.authority}
			header_count += 1
		}

		headers = header_storage[:header_count]
	}

	return Request {
			method = received_method(head.method),
			method_text = head.method,
			authority = head.authority,
			path = head.path,
			query = head.query,
			version = head.version,
			headers = headers,
			content_length = head.content_length,
			has_content_length = head.has_content_length,
			chunked = head.chunked,
			_expect_continue = head.expect_continue,
		},
		status
}

CRLF :: http1.CRLF
HTTP_HEADERS_END :: http1.HTTP_HEADERS_END
HTTP_VERSION :: http1.HTTP_VERSION
HTTP_VERSION_1_0 :: http1.HTTP_VERSION_1_0

// Request fields borrow the connection's buffers and remain valid during routing.
Header :: async.HTTP_Header
HTTP_Method :: async.HTTP_Method

MAX_PATH_PARAMETERS :: 8

// HPACK and QPACK let a client split one Cookie field into a field per crumb.
// The server joins them with "; " (RFC 9113 section 8.2.3, RFC 9114 section
// 4.2.1), so a handler reads one cookie header on every protocol. Empty
// crumbs are skipped; present is false when no crumb is left. ok is false
// only when the joined value cannot be allocated. The drivers copy every
// other field and leave out the fields named "cookie", which this replaces.
cookie_crumbs_join :: proc(fields: []$T, allocator: mem.Allocator) -> (value: string, present, ok: bool) {
	count, joined := async.request_cookies_size(fields)

	if count == 0 {
		return "", false, true
	}

	storage, error := make([]u8, joined, allocator)

	if error != nil {
		return "", false, false
	}

	at := 0
	return async.request_cookies_join(storage, &at, fields), true, true
}

Path_Parameter :: struct {
	name:  string,
	value: string,
}

Request :: struct {
	early_data:           bool,
	// Borrowed during owner calls; retain scope/create Binding before escape.
	resources:            async.Budget_Scope,
	backing_allocator:    mem.Allocator,
	allocator:            mem.Allocator,
	// Borrowed until handler return; retain explicitly for independently owned work.
	cancellation:         Request_Context,
	// Generated ID is zero when observability is disabled. Route is a matched
	// bounded template; never assign a raw user path or query here.
	request_id:           u64,
	route:                string,
	_observe:             bool,
	// The peer holds its body back until "100 Continue" (HTTP/1.1 only).
	_expect_continue:     bool,
	// What arrived, as async's shared type: method, method_text, path, query,
	// authority, headers, trailers and body. Pass request.http where an
	// async.HTTP_Received_Request is taken. method_text is the token as sent,
	// which an .Unknown method needs.
	using http:           async.HTTP_Received_Request,
	version:              string,
	// Negotiated Extended CONNECT protocol; empty for ordinary HTTP requests.
	protocol:             string,
	content_length:       int,
	has_content_length:   bool,
	// Transfer-Encoding was chunked; content_length is decoded length at dispatch.
	chunked:              bool,
	path_parameters:      [MAX_PATH_PARAMETERS]Path_Parameter,
	path_parameter_count: int,
}

// A token no decoder accepts never gets here, so the parse cannot fail.
received_method :: proc(text: string) -> HTTP_Method {
	method, _ := async.http_method_parse(text)

	return method
}

header_value :: proc(request: ^Request, name: string) -> string {
	for header in request.headers {
		if strings.equal_fold(header.name, name) {
			return header.value
		}
	}

	return ""
}

// Returns .None on success. The handler chooses the HTTP response on failure.
read_json :: proc(request: ^Request, input: ^$T) -> HTTP_Status {
	content_type := header_value(request, "Content-Type")

	if separator := strings.index(content_type, ";"); separator >= 0 {
		content_type = content_type[:separator]
	}

	if !strings.equal_fold(strings.trim_space(content_type), "application/json") {
		return .Unsupported_Media_Type
	}

	// HTTP/2 and HTTP/3 delimit a body by the end of its stream.
	framed := request.version == "HTTP/2" || request.version == "HTTP/3"
	if !framed && !request.has_content_length && !request.chunked {
		return .Length_Required
	}

	err := json.unmarshal(request.body, input, allocator = request.allocator)

	if err == .Out_Of_Memory {
		log.error("Could not allocate JSON request data:", err)

		return .Internal_Server_Error
	}

	if err != nil {
		return .Bad_Request
	}

	return .None
}

Chunk_Request :: struct {
	decoder: http1.Chunk_Decoder,
	input:   [2048]u8,
}

chunk_error_status :: proc(error: async.HTTP_Parse_Error) -> HTTP_Status {
	if cause, ok := error.(async.HTTP_Error); ok {
		#partial switch cause {
		case .Body_Oversized, .Header_Oversized, .Header_Limit:
			return .Content_Too_Large
		}
	}

	return .Bad_Request
}

route_parameter_name :: proc(name: string) -> bool {
	if name == "" {
		return false
	}

	for index in 0 ..< len(name) {
		c := name[index]
		if is_alpha(c) || c == '_' {
			continue
		}
		if index > 0 && is_digit(c) {
			continue
		}

		return false
	}

	return true
}

// A pattern segment ":name" captures one path segment. A last segment "*name"
// captures the rest of the path, one or more segments, as one value with its
// slashes; "*name?" also matches when nothing is left and then captures "".
match_route :: proc(request: ^Request, method: HTTP_Method, pattern: string) -> bool {
	request.path_parameters = {}
	request.path_parameter_count = 0

	if request.method != method {
		return false
	}
	if !strings.has_prefix(pattern, "/") {
		return false
	}
	if !strings.has_prefix(request.path, "/") {
		return false
	}
	// "/" is the one path whose slash ends it; a root catch-all sees nothing left.
	if strings.has_suffix(pattern, "/") != strings.has_suffix(request.path, "/") &&
	   !(request.path == "/" && strings.has_prefix(pattern, "/*")) {
		return false
	}

	parameters: [MAX_PATH_PARAMETERS]Path_Parameter
	count := 0
	pattern_remaining := pattern[1:]
	path_remaining := request.path[1:]

	for {
		pattern_segment, has_pattern := strings.split_iterator(&pattern_remaining, "/")
		path_rest := path_remaining
		path_segment, has_path := strings.split_iterator(&path_remaining, "/")

		if has_pattern && strings.has_prefix(pattern_segment, "*") {
			name := pattern_segment[1:]
			optional := strings.has_suffix(name, "?")
			if optional {
				name = name[:len(name) - 1]
			}
			// The rest of the path, with no empty segment in it.
			value := path_rest if has_path else ""
			if !route_parameter_name(name) || len(pattern_remaining) > 0 || strings.has_suffix(pattern, "/") ||
			   (value == "" && !optional) || (has_path && path_segment == "") || strings.contains(value, "//") {
				return false
			}
			if count == len(parameters) {
				return false
			}
			for parameter in parameters[:count] {
				if parameter.name == name {
					return false
				}
			}
			parameters[count] = {name, value}
			count += 1
			request.path_parameters = parameters
			request.path_parameter_count = count
			if request._observe && len(pattern) <= MAX_EVENT_ROUTE_BYTES {
				request.route = pattern
			}

			return true
		}

		if !has_pattern || !has_path {
			if has_pattern != has_path {
				return false
			}

			// Publish captures only after the whole route matches.
			request.path_parameters = parameters
			request.path_parameter_count = count
			if request._observe && len(pattern) <= MAX_EVENT_ROUTE_BYTES {
				request.route = pattern
			}

			return true
		}

		if strings.has_prefix(pattern_segment, ":") {
			name := pattern_segment[1:]
			if !route_parameter_name(name) || path_segment == "" {
				return false
			}
			if count == len(parameters) {
				return false
			}

			for parameter in parameters[:count] {
				if parameter.name == name {
					return false
				}
			}

			parameters[count] = {name, path_segment}
			count += 1
		} else if pattern_segment != path_segment {
			return false
		}
	}
}

path_value :: proc(request: ^Request, name: string) -> string {
	for parameter in request.path_parameters[:request.path_parameter_count] {
		if parameter.name == name {
			return parameter.value
		}
	}

	return ""
}

not_found :: proc(request: ^Request) -> Response {
	return make_response(
		request,
		.Not_Found,
		[]Header{{"Content-Type", "text/html; charset=utf-8"}},
		transmute([]u8)string("Not Found"),
	)
}

// Keep existing Saba names while sharing the protocol status vocabulary.
HTTP_Status :: async.HTTP_Status
status_text :: async.http_status_text
