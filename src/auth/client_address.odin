package saba_auth

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import core "../core"

// Resolve on the connection owner and copy out of socket/stack/request storage.
// allocator must belong to the caller; an offload job supplies its own arena.
resolve_client_address :: proc(
	connection: ^core.Connection,
	request: ^core.Request,
	resolver: Client_Address_Resolver,
	allocator: mem.Allocator,
) -> (
	string,
	core.HTTP_Status,
) {
	if connection == nil || request == nil {
		return "", .Internal_Server_Error
	}
	peer, error := net.peer_endpoint(connection.socket)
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
Client_Address_Resolver :: struct {
	data:    rawptr,
	resolve: proc(data: rawptr, peer: net.Address, headers: []core.Header) -> (net.Address, bool),
}

Proxy_Range :: struct {
	address: net.Address,
	bits:    int,
}
// The list is host-owned and immutable after trusted_proxies_resolver
// validated it: the resolver keeps the pointer and does not re-validate per
// request. Build a new resolver after any change.
Trusted_Proxies :: struct {
	ranges:              []Proxy_Range,
	// Zero selects the hard ceilings below; smaller positive limits are allowed.
	max_hops, max_bytes: int,
}
MAX_PROXY_RANGES :: 64
MAX_FORWARDED_HOPS :: 32
MAX_FORWARDED_BYTES :: 2048

@(private)
is_digit :: proc(c: rune) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
is_hex_digit :: proc(c: rune) -> bool {
	return is_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

// One to three decimal digits with no leading zero: an IPv4 octet or CIDR width.
@(private)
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
@(private)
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

@(private)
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

@(private)
trusted_proxies_valid :: proc(proxies: ^Trusted_Proxies) -> bool {
	if proxies == nil ||
	   len(proxies.ranges) > MAX_PROXY_RANGES ||
	   proxies.max_hops < 0 ||
	   proxies.max_hops > MAX_FORWARDED_HOPS ||
	   proxies.max_bytes < 0 ||
	   proxies.max_bytes > MAX_FORWARDED_BYTES {
		return false
	}

	for item in proxies.ranges {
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

@(private)
proxy_range_contains :: proc(item: Proxy_Range, address: net.Address) -> bool {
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

@(private)
is_trusted_proxy :: proc(proxies: ^Trusted_Proxies, address: net.Address) -> bool {
	for item in proxies.ranges {
		if proxy_range_contains(item, address) {
			return true
		}
	}

	return false
}

// Validates proxies once. The returned resolver points at it; see Trusted_Proxies.
trusted_proxies_resolver :: proc(proxies: ^Trusted_Proxies) -> (Client_Address_Resolver, bool) {
	if !trusted_proxies_valid(proxies) {
		return {}, false
	}

	return {proxies, resolve_through_proxies}, true
}

// X-Forwarded-For is the only supported forwarding format. Parse all repeated
// fields as one bounded list, then walk right-to-left across explicitly trusted
// hops. An untrusted socket peer bypasses headers entirely. Missing XFF falls
// back to that peer; malformed/oversized XFF from trusted peers fails closed.
@(private)
resolve_through_proxies :: proc(data: rawptr, peer: net.Address, headers: []core.Header) -> (net.Address, bool) {
	proxies := cast(^Trusted_Proxies)data
	if proxies == nil {
		return nil, false
	}
	selected := canonical_address(peer)
	if selected == nil {
		return nil, false
	}
	if !is_trusted_proxy(proxies, selected) {
		return selected, true
	}
	// The list was validated by trusted_proxies_resolver. The clamp only keeps
	// the fixed hop array in bounds should a host break the immutability rule.
	max_hops, max_bytes := proxies.max_hops, proxies.max_bytes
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
		if !is_trusted_proxy(proxies, selected) {
			break
		}
		selected = addresses[i]
	}

	return selected, true
}
