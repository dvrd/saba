package saba_core

import async "shared:async"
import http3 "shared:async/http/v3"
import "core:net"
import "core:testing"
import "core:time"

@(test)
http3_inherits_client_auth_policy_and_requires_explicit_disable :: proc(t: ^testing.T) {
	identity := https80_make_certificate(t)
	defer async.certificate_destroy(identity)
	identity_slot := [1]^async.Certificate{identity}
	roots: async.Cert_Pool
	added, failure := async.cert_pool_parse(&roots, transmute([]u8)string(HTTPS80_TEST_CERT))
	assert(added && failure == nil)
	defer async.cert_pool_destroy(&roots)
	require := async.Client_Auth_Config {
		client_auth = .Require_And_Verify_Client_Cert,
		client_cas  = roots.roots[:roots.count],
	}

	keys: async.Server_Ticket_Keys
	assert(async.server_ticket_keys_init(&keys) == nil)
	defer async.server_ticket_keys_destroy(&keys)
	tickets := async.Server_Ticket_Config {
		keys         = &keys,
		lifetime     = time.Hour,
		policy_epoch = 1,
	}

	tcp := TLS_Config {
		certificates = identity_slot[:],
		client_auth  = &require,
		tickets      = &tickets,
	}

	runtime: Server_Runtime
	owner: Http3
	probe: H3_Probe
	h3_unit_init(&runtime, &owner, &probe)
	defer h3_unit_destroy(&runtime)
	runtime.config.tls = &tcp
	owner.config.certificates = identity_slot[:]
	owner.config.endpoint = {net.IP4_Loopback, 0}
	_, ok := http3_listen(&owner)
	testing.expect(t, ok)
	testing.expect(t, owner.live.config.client_auth == &require)
	testing.expect(t, owner.live.config.tickets == &tickets)
	http3.listener_close(&owner.live)
	// Different policies are explicit. Merely enabling UDP cannot silently turn
	// off a TLS client-certificate requirement on the same application handler.
	disabled := async.Client_Auth_Config {
		client_auth = .No_Client_Cert,
	}

	owner.config.client_auth = &disabled
	owner.config.endpoint.port = 0
	owner.config.disable_tickets = true
	_, ok = http3_listen(&owner)
	testing.expect(t, ok)
	testing.expect(t, owner.live.config.client_auth == &disabled)
	testing.expect(t, owner.live.config.tickets == nil)
	http3.listener_close(&owner.live)
	invalid := async.Client_Auth_Config {
		client_auth = .Require_And_Verify_Client_Cert,
	}

	owner.config.client_auth = &invalid
	owner.config.endpoint.port = 0
	_, ok = http3_listen(&owner)
	testing.expect(t, !ok && !owner.live.have_socket)
}
