package saba_auth

import core "shared:auth/core"
import mapping "shared:auth/http"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:time"
import server "../core"

system_clock :: proc() -> core.Clock {
	return {now_unix = proc(_: rawptr) -> i64 {return time.to_unix_seconds(time.now())}}
}
handles :: proc(request: ^server.Request) -> bool {
	if request == nil {
		return false
	}

	_, ok := mapping.match(request.method, request.path)

	return ok
}
// Service and all of its host-owned dependencies outlive active requests.
handler :: proc(data: rawptr, conn: ^server.Connection, request: ^server.Request) -> server.Response {
	return handle(cast(^core.Service)data, conn, request)
}

// Adapter is an optional host-owned service/resolver bundle for server.handler_data.
Adapter :: struct {
	service:  ^core.Service,
	identity: Identity_Resolver,
}

adapter_handler :: proc(data: rawptr, conn: ^server.Connection, request: ^server.Request) -> server.Response {
	adapter := cast(^Adapter)data
	if adapter == nil {
		return {status = .Internal_Server_Error}
	}

	return handle(adapter.service, conn, request, adapter.identity)
}

// The peer identity is the socket address unless resolver says otherwise. Never
// derive it from forwarded headers without a trusted-proxy policy.
handle :: proc(
	service: ^core.Service,
	conn: ^server.Connection,
	request: ^server.Request,
	resolver := Identity_Resolver{},
) -> server.Response {
	if service == nil || conn == nil || request == nil || service.clock.now_unix == nil {
		return {status = .Internal_Server_Error}
	}
	identity, status := resolve_identity(conn, request, resolver, request.allocator)
	if status != .None {
		return {status = status}
	}
	call := core.Call {
		allocator     = request.allocator,
		peer_identity = identity,
		now_unix      = service.clock.now_unix(service.clock.data),
		now_tick      = time.tick_now(),
	}
	mapped := mapping.Request {
		allocator          = request.allocator,
		method             = request.method,
		path               = request.path,
		query              = request.query,
		headers            = request.headers,
		body               = request.body,
		has_content_length = request.has_content_length || request.chunked,
	}
	response := mapping.handle(service, call, &mapped)
	if mapped.route.pattern != "" {
		request.route = mapped.route.pattern
	}
	return {status = response.status, headers = response.headers, body = response.body}
}

// Resolve on the connection owner and copy out of socket/stack/request storage.
// allocator must belong to the caller; an offload job supplies its own arena.
resolve_identity :: proc(
	conn: ^server.Connection,
	request: ^server.Request,
	resolver: Identity_Resolver,
	allocator: mem.Allocator,
) -> (
	string,
	server.HTTP_Status,
) {
	if conn == nil || request == nil {
		return "", .Internal_Server_Error
	}
	peer, error := net.peer_endpoint(conn.socket)
	if error != .None {
		return "", .Internal_Server_Error
	}
	address := canonical_address(peer.address)
	if resolver.resolve != nil {
		resolved, ok := resolver.resolve(resolver.data, address, request.headers)
		if !ok || resolved == nil {
			return "", .Bad_Request
		}
		address = canonical_address(resolved)
	}
	storage: [128]u8
	text := fmt.bprintf(storage[:], "%v", address)
	owned, allocation_error := strings.clone(text, allocator)
	if allocation_error != nil {
		return "", .Internal_Server_Error
	}
	return owned, .None
}

// Resolvers and callback data are host-owned, immutable and valid until every
// synchronous handler returns. Callbacks must be bounded and concurrency-safe.
// A nil callback selects the socket peer. False rejects the request before auth.
Identity_Resolver :: struct {
	data:    rawptr,
	resolve: proc(data: rawptr, peer: net.Address, headers: []server.Header) -> (net.Address, bool),
}

Proxy_Range :: struct {
	address: net.Address,
	bits:    int,
}
// The policy is host-owned and immutable after trusted_proxy_resolver
// validated it: the resolver keeps the pointer and does not re-validate per
// request. Build a new resolver after any change.
Trusted_Proxy_Policy :: struct {
	ranges:              []Proxy_Range,
	// Zero selects the hard ceilings below; smaller positive limits are allowed.
	max_hops, max_bytes: int,
}
MAX_PROXY_RANGES :: 64
MAX_FORWARDED_HOPS :: 32
MAX_FORWARDED_BYTES :: 2048

is_digit :: proc(c: rune) -> bool {
	return c >= '0' && c <= '9'
}

is_hex_digit :: proc(c: rune) -> bool {
	return is_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

// One to three decimal digits with no leading zero: an IPv4 octet or CIDR width.
short_decimal :: proc(text: string) -> (value: int, ok: bool) {
	if len(text) == 0 || len(text) > 3 || (len(text) > 1 && text[0] == '0') {
		return
	}

	for c in text {
		if !is_digit(c) {
			return 0, false
		}
		value = value * 10 + int(c - '0')
	}

	return value, true
}

// Only bare IP literals are accepted: no port, brackets, zone, hostname,
// abbreviated IPv4, leading-zero IPv4 octets, quoting or obfuscated identifiers.
ip_literal :: proc(text: string) -> (net.Address, bool) {
	if len(text) == 0 || len(text) > 45 {
		return nil, false
	}

	if strings.contains(text, ":") {
		for c in text {
			if !is_hex_digit(c) && c != ':' && c != '.' {
				return nil, false
			}
		}

		if strings.contains(text, ".") {
			_, ok := ip_literal(text[strings.last_index(text, ":") + 1:])
			if !ok {
				return nil, false
			}
		}

		address, ok := net.parse_ip6_address(text)
		return address, ok
	}

	address: net.IP4_Address
	remaining := text

	for i in 0 ..< 4 {
		end := strings.index(remaining, ".")
		if (i < 3 && end < 0) || (i == 3 && end >= 0) {
			return nil, false
		}
		part := remaining
		if end >= 0 {
			part = remaining[:end]
		}
		n, ok := short_decimal(part)
		if !ok || n > 255 {
			return nil, false
		}
		address[i] = u8(n)
		if end >= 0 {
			remaining = remaining[end + 1:]
		}
	}

	return address, true
}

canonical_address :: proc(address: net.Address) -> net.Address {
	if v6, ok := address.(net.IP6_Address);
	   ok && v6[0] == 0 && v6[1] == 0 && v6[2] == 0 && v6[3] == 0 && v6[4] == 0 && v6[5] == 0xffff {
		return net.IP4_Address{u8(u16(v6[6]) >> 8), u8(v6[6]), u8(u16(v6[7]) >> 8), u8(v6[7])}
	}

	return address
}

// Parse explicit CIDR configuration once at startup. No DNS or allocation.
parse_proxy_range :: proc(cidr: string) -> (Proxy_Range, bool) {
	separator := strings.index(cidr, "/")
	if separator < 0 {
		return {}, false
	}
	address, ok := ip_literal(cidr[:separator])
	if !ok {
		return {}, false
	}
	bits, bits_ok := short_decimal(cidr[separator + 1:])
	if !bits_ok {
		return {}, false
	}
	maximum := 32
	if _, v6 := address.(net.IP6_Address); v6 {
		maximum = 128
	}
	if bits > maximum {
		return {}, false
	}
	normalized := canonical_address(address)

	if maximum == 128 {
		if _, v4 := normalized.(net.IP4_Address); v4 {
			if bits < 96 {
				return {}, false
			}
			bits -= 96
		}
	}

	return {normalized, bits}, true
}

proxy_policy_valid :: proc(policy: ^Trusted_Proxy_Policy) -> bool {
	if policy == nil ||
	   len(policy.ranges) > MAX_PROXY_RANGES ||
	   policy.max_hops < 0 ||
	   policy.max_hops > MAX_FORWARDED_HOPS ||
	   policy.max_bytes < 0 ||
	   policy.max_bytes > MAX_FORWARDED_BYTES {
		return false
	}

	for item in policy.ranges {
		maximum := 0

		switch _ in item.address {
		case net.IP4_Address:
			maximum = 32
		case net.IP6_Address:
			maximum = 128
		case:
			return false
		}

		if item.bits < 0 || item.bits > maximum {
			return false
		}
		// Configure mapped CIDRs through parse_proxy_range so widths are canonical.
		if canonical_address(item.address) != item.address {
			return false
		}
	}

	return true
}

proxy_contains :: proc(item: Proxy_Range, address: net.Address) -> bool {
	switch network in item.address {
	case net.IP4_Address:
		candidate, ok := address.(net.IP4_Address)
		if !ok {
			return false
		}

		for i in 0 ..< 4 {
			width := clamp(item.bits - i * 8, 0, 8)
			mask := u8(u32(0xff) << u32(8 - width))
			if candidate[i] & mask != network[i] & mask {
				return false
			}
		}
	case net.IP6_Address:
		candidate, ok := address.(net.IP6_Address)
		if !ok {
			return false
		}

		for i in 0 ..< 8 {
			width := clamp(item.bits - i * 16, 0, 16)
			mask := u16(u32(0xffff) << u32(16 - width))
			if u16(candidate[i]) & mask != u16(network[i]) & mask {
				return false
			}
		}

	case:
		return false
	}

	return true
}

is_trusted_proxy :: proc(policy: ^Trusted_Proxy_Policy, address: net.Address) -> bool {
	for item in policy.ranges {
		if proxy_contains(item, address) {
			return true
		}
	}

	return false
}

// Validates policy once. The returned resolver points at it; see Trusted_Proxy_Policy.
trusted_proxy_resolver :: proc(policy: ^Trusted_Proxy_Policy) -> (Identity_Resolver, bool) {
	if !proxy_policy_valid(policy) {
		return {}, false
	}

	return {policy, resolve_trusted_proxy}, true
}

// X-Forwarded-For is the only supported forwarding format. Parse all repeated
// fields as one bounded list, then walk right-to-left across explicitly trusted
// hops. An untrusted socket peer bypasses headers entirely. Missing XFF falls
// back to that peer; malformed/oversized XFF from trusted peers fails closed.
resolve_trusted_proxy :: proc(data: rawptr, peer: net.Address, headers: []server.Header) -> (net.Address, bool) {
	policy := cast(^Trusted_Proxy_Policy)data
	if policy == nil {
		return nil, false
	}
	selected := canonical_address(peer)
	if selected == nil {
		return nil, false
	}
	if !is_trusted_proxy(policy, selected) {
		return selected, true
	}
	// The policy was validated by trusted_proxy_resolver. The clamp only keeps
	// the fixed hop array in bounds should a host break the immutability rule.
	max_hops, max_bytes := policy.max_hops, policy.max_bytes
	if max_hops <= 0 || max_hops > MAX_FORWARDED_HOPS {
		max_hops = MAX_FORWARDED_HOPS
	}
	if max_bytes <= 0 || max_bytes > MAX_FORWARDED_BYTES {
		max_bytes = MAX_FORWARDED_BYTES
	}
	addresses: [MAX_FORWARDED_HOPS]net.Address
	count, bytes := 0, 0
	if len(headers) > 128 {
		return nil, false
	}

	for field in headers {
		if !strings.equal_fold(field.name, "X-Forwarded-For") {
			continue
		}
		if len(field.value) > max_bytes - bytes {
			return nil, false
		}
		bytes += len(field.value)
		remaining := field.value

		for {
			end := strings.index(remaining, ",")
			part := remaining
			if end >= 0 {
				part = remaining[:end]
			}
			if count == max_hops {
				return nil, false
			}
			address, ok := ip_literal(strings.trim(part, " \t"))
			if !ok {
				return nil, false
			}
			addresses[count] = canonical_address(address)
			count += 1
			if end < 0 {
				break
			}
			remaining = remaining[end + 1:]
		}
	}

	for i := count - 1; i >= 0; i -= 1 {
		if !is_trusted_proxy(policy, selected) {
			break
		}
		selected = addresses[i]
	}

	return selected, true
}
