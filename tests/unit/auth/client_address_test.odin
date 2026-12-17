package saba_auth

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"
import core "../core"

fixture_ip :: proc(text: string) -> net.Address {
	address, ok := ip_literal(text)
	assert(ok)

	return canonical_address(address)
}
fixture_range :: proc(text: string) -> Proxy_Range {
	item, ok := parse_proxy_range(text)
	assert(ok)

	return item
}

@(test)
strict_ip_and_cidr_inputs :: proc(t: ^testing.T) {
	for text in ([]string{"127.0.0.1", "0.0.0.0", "255.255.255.255", "::1", "2001:db8::1", "::ffff:192.0.2.7"}) {
		_, ok := ip_literal(text)
		testing.expectf(t, ok, "%s", text)
	}

	for text in ([]string {
			"",
			"127.1",
			"127.000.0.1",
			"256.1.1.1",
			"1.2.3.4:80",
			"[::1]",
			"[::1]:80",
			"fe80::1%lo0",
			"localhost",
			"unknown",
			"_hidden",
			"\"::1\"",
			" 1.2.3.4",
			"1.2.3.4 ",
			"0x7f.0.0.1",
			"1.2.3.4.",
			"1:2:3:4:5:6:7:8:9",
			"1::2::3",
			"::ffff:192.000.2.7",
		}) {
		_, ok := ip_literal(text)
		testing.expectf(t, !ok, "accepted %s", text)
	}

	for text in ([]string{"127.0.0.1/32", "10.2.3.4/0", "2001:db8::/33", "::/0", "::1/128", "::ffff:192.0.2.0/120"}) {
		_, ok := parse_proxy_range(text)
		testing.expectf(t, ok, "%s", text)
	}

	for text in ([]string {
			"127.0.0.1",
			"127.0.0.1/33",
			"::1/129",
			"::1/-1",
			"::1/+1",
			"::1/01",
			"::1/1/2",
			"::ffff:192.0.2.0/95",
			"127.0.0.1/",
			"127.0.0.1/32 ",
		}) {
		_, ok := parse_proxy_range(text)
		testing.expectf(t, !ok, "accepted %s", text)
	}

	for item in ([]struct {
			cidr, inside, outside: string,
		} {
			{"192.0.2.17/24", "192.0.2.255", "192.0.3.0"},
			{"192.0.2.1/32", "192.0.2.1", "192.0.2.0"},
			{"128.0.0.0/1", "255.255.255.255", "127.255.255.255"},
			{"2001:db8::/32", "2001:db8:ffff::1", "2001:db9::"},
			{"2001:db8:0:0:8000::/65", "2001:db8:0:0:ffff::1", "2001:db8:0:0:7fff::"},
			{"::1/128", "::1", "::2"},
			{"::ffff:192.0.2.0/120", "192.0.2.9", "192.0.3.9"},
		}) {
		range := fixture_range(item.cidr)
		testing.expect(t, proxy_range_contains(range, fixture_ip(item.inside)))
		testing.expect(t, !proxy_range_contains(range, fixture_ip(item.outside)))
	}

	testing.expect(t, !proxy_range_contains(fixture_range("0.0.0.0/0"), fixture_ip("::1")))
	testing.expect(t, !proxy_range_contains(fixture_range("::/0"), fixture_ip("1.2.3.4")))
}

@(test)
proxy_chain_trust_and_strict_repeated_header_policy :: proc(t: ^testing.T) {
	proxies := Trusted_Proxies {
		ranges = {fixture_range("10.0.0.0/8"), fixture_range("2001:db8:ffff::/48")},
	}

	resolver, valid := trusted_proxies_resolver(&proxies)
	assert(valid)
	peer := fixture_ip("10.0.0.9")

	for item in ([]struct {
			headers:  []core.Header,
			expected: string,
			ok:       bool,
		} {
			{nil, "10.0.0.9", true},
			{{{"X-Forwarded-For", "192.0.2.1"}}, "192.0.2.1", true},
			{{{"X-Forwarded-For", "6.6.6.6, 192.0.2.1, 10.0.0.2"}}, "192.0.2.1", true},
			{{{"X-Forwarded-For", "6.6.6.6, 192.0.2.1"}, {"x-forwarded-for", "10.0.0.2"}}, "192.0.2.1", true},
			{{{"X-Forwarded-For", "2001:db8::1, 2001:db8:ffff::2, 10.0.0.2"}}, "2001:db8::1", true},
			{{{"X-Forwarded-For", "::ffff:192.0.2.1"}}, "192.0.2.1", true},
			{{{"X-Forwarded-For", "10.0.0.1,10.0.0.2"}}, "10.0.0.1", true},
			{{{"Forwarded", "for=192.0.2.1"}, {"X-Real-IP", "192.0.2.1"}}, "10.0.0.9", true},
			{{{"X-Forwarded-For", ""}}, "", false},
			{{{"X-Forwarded-For", "192.0.2.1,"}}, "", false},
			{{{"X-Forwarded-For", "192.0.2.1,,10.0.0.2"}}, "", false},
			{{{"X-Forwarded-For", "garbage,192.0.2.1"}}, "", false},
			{{{"X-Forwarded-For", "[::1]:80"}}, "", false},
			{{{"X-Forwarded-For", "192.0.2.1"}, {"X-Forwarded-For", "bad"}}, "", false},
		}) {
		address, ok := resolver.resolve(resolver.data, peer, item.headers)
		testing.expect_value(t, ok, item.ok)
		if ok {
			testing.expect_value(t, address, fixture_ip(item.expected))
		}
		// Untrusted direct clients cannot change identity, even with malformed XFF.
		direct, direct_ok := resolver.resolve(resolver.data, fixture_ip("192.0.2.55"), item.headers)
		testing.expect(t, direct_ok)
		testing.expect_value(t, direct, fixture_ip("192.0.2.55"))
	}
}

@(test)
proxy_resource_limits_and_no_allocator_dependency :: proc(t: ^testing.T) {
	proxies := Trusted_Proxies {
		ranges    = {fixture_range("10.0.0.0/8")},
		max_hops  = 2,
		max_bytes = 32,
	}

	resolver, valid := trusted_proxies_resolver(&proxies)
	assert(valid)
	peer := fixture_ip("10.0.0.9")

	for item in ([]struct {
			value: string,
			ok:    bool,
		} {
			{"192.0.2.1,10.0.0.2", true},
			{"192.0.2.1,10.0.0.2,10.0.0.3", false},
			{"192.0.2.1                       ", true},
			{"192.0.2.1                        ", false},
		}) {
		_, ok := resolver.resolve(resolver.data, peer, {{"X-Forwarded-For", item.value}})
		testing.expect_value(t, ok, item.ok)
	}

	for &invalid in ([]Trusted_Proxies {
			{max_hops = -1},
			{max_hops = 33},
			{max_bytes = -1},
			{max_bytes = 2049},
			{ranges = {{nil, 0}}},
			{ranges = {{net.IP4_Any, 33}}},
			{ranges = {{net.IP6_Any, -1}}},
		}) {
		_, ok := trusted_proxies_resolver(&invalid)
		testing.expect(t, !ok)
	}

	ranges: [65]Proxy_Range
	proxies.ranges = ranges[:]
	testing.expect(t, !trusted_proxies_valid(&proxies))
	proxies.ranges = {fixture_range("10.0.0.0/8")}
	proxies.max_hops = 0
	proxies.max_bytes = 0
	headers := []core.Header{{"X-Forwarded-For", "192.0.2.1"}, {"X-Forwarded-For", "2001:db8:ffff::1"}}
	proxies.ranges = {fixture_range("10.0.0.0/8"), fixture_range("2001:db8:ffff::/48")}
	old := context
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	address, ok := resolver.resolve(resolver.data, peer, headers)
	_, parsed := parse_proxy_range("2001:db8::/32")
	context = old
	testing.expect(t, ok && parsed)
	testing.expect_value(t, address, fixture_ip("192.0.2.1"))
	exact_list := fmt.aprintf(
		"%s192.0.2.1",
		strings.repeat("10.0.0.1,", 31, context.temp_allocator),
		allocator = context.temp_allocator,
	)
	_, ok = resolver.resolve(resolver.data, peer, {{"X-Forwarded-For", exact_list}})
	testing.expect(t, ok, "exactly 32 hops")
	exact_bytes := fmt.aprintf(
		"192.0.2.1%s",
		strings.repeat(" ", MAX_FORWARDED_BYTES - 9, context.temp_allocator),
		allocator = context.temp_allocator,
	)
	_, ok = resolver.resolve(resolver.data, peer, {{"X-Forwarded-For", exact_bytes}})
	testing.expect(t, ok, "exactly 2048 value bytes")
	_, ok = resolver.resolve(resolver.data, peer, {{"X-Forwarded-For", exact_bytes}, {"X-Forwarded-For", "1"}})
	testing.expect(t, !ok, "aggregate bytes exceed cap before parsing excess field")
	many_headers: [129]core.Header

	for &field in many_headers {
		field = {"X-Other", "ignored"}
	}

	many_headers[0] = {"X-Forwarded-For", "192.0.2.1"}
	_, ok = resolver.resolve(resolver.data, peer, many_headers[:128])
	testing.expect(t, ok)
	_, ok = resolver.resolve(resolver.data, peer, many_headers[:])
	testing.expect(t, !ok)
	exact_ranges: [MAX_PROXY_RANGES]Proxy_Range

	for &item in exact_ranges {
		item = fixture_range("10.0.0.0/8")
	}

	proxies.ranges = exact_ranges[:]
	testing.expect(t, trusted_proxies_valid(&proxies))

	long_list := fmt.aprintf(
		"%s192.0.2.1",
		strings.repeat("10.0.0.1,", 32, context.temp_allocator),
		allocator = context.temp_allocator,
	)
	_, ok = resolver.resolve(resolver.data, peer, {{"X-Forwarded-For", long_list}})
	testing.expect(t, !ok)
}

@(test)
resolver_validates_the_policy_at_construction_not_per_request :: proc(t: ^testing.T) {
	proxies := Trusted_Proxies {
		ranges = {fixture_range("10.0.0.0/8")},
	}

	resolver, valid := trusted_proxies_resolver(&proxies)
	assert(valid)
	_, nil_ok := resolve_through_proxies(nil, fixture_ip("10.0.0.9"), nil)
	testing.expect(t, !nil_ok, "missing proxies fails closed")

	// Breaking the immutability rule is the host's bug: it is not re-detected on
	// each request, but it can never index past the fixed hop array.
	proxies.max_hops = 1000
	hops := fmt.aprintf("%s192.0.2.1", strings.repeat("10.0.0.1,", 40, context.temp_allocator), allocator = context.temp_allocator)
	_, ok := resolver.resolve(resolver.data, fixture_ip("10.0.0.9"), {{"X-Forwarded-For", hops}})
	testing.expect(t, !ok, "hop count stays bounded by the hard ceiling")
	proxies.max_hops = 0
	proxies.ranges = {fixture_range("10.0.0.0/8"), fixture_range("172.16.0.0/12")}
	address, resolved := resolver.resolve(resolver.data, fixture_ip("10.0.0.9"), {{"X-Forwarded-For", "192.0.2.1"}})
	testing.expect(t, resolved)
	testing.expect_value(t, address, fixture_ip("192.0.2.1"))
	_, valid_again := trusted_proxies_resolver(&proxies)
	testing.expect(t, valid_again)
}
