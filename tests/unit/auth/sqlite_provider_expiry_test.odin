package saba_auth
import "shared:async"
import conformance "shared:auth/conformance"
import auth "shared:auth/core"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import db "shared:kakunou"

Provider_Delay :: struct {
	now:     i64,
	delayed: bool,
}
provider_delay_clock :: proc(data: rawptr) -> i64 {
	return sync.atomic_load(&(cast(^Provider_Delay)data).now)
}
// Answers as Google or Apple, on the fake provider's thread. A delayed provider
// moves the clock past the sign-in's expiry before its last answer.
provider_delay_answer :: proc(data: rawptr, request: ^async.HTTP_Received_Request) -> async.HTTP_Response {
	p := cast(^Provider_Delay)data

	switch request.path {
	case "/auth/keys":
		if p.delayed {
			sync.atomic_store(&p.now, 1_700_000_005)
		}
		return {status = .OK, body = #load("../../tests/fixtures/auth/apple_jwks.json")}
	case "/auth/token":
		return {status = .OK, body = #load("../../tests/fixtures/auth/apple_token.json")}
	case "/token":
		return {status = .OK, body = transmute([]u8)string(`{"access_token":"offline-fixture"}`)}
	case "/oauth2/v3/userinfo":
		if p.delayed {
			sync.atomic_add(&p.now, 601)
		}
		return {
			status = .OK,
			body = transmute([]u8)string(`{"sub":"fixture-subject","email":"fixture@example.test","email_verified":true}`),
		}
	}

	return {status = .Not_Found}
}
@(test)
late_provider_work_cannot_create_account_or_code_after_expiry :: proc(t: ^testing.T) {
	for apple in ([?]bool{false, true}) {
		for delayed in ([?]bool{false, true}) {
			database := fixture_database()
			defer db.close(database)
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena)
			defer mem.dynamic_arena_destroy(&arena)
			allocator := mem.dynamic_arena_allocator(&arena)
			clock := Provider_Delay {
				now     = 1_700_000_000,
				delayed = delayed,
			}
			fake: conformance.Fake_Provider
			conformance.fake_provider_start(&fake, provider_delay_answer, &clock)
			defer conformance.fake_provider_stop(&fake)

			provider := auth.Provider.Apple if apple else .Google
			config := auth.Config {
				public_origin  = "https://app.example.test",
				client_id      = "client",
				redirect_count = 1,
			}

			config.redirect_uris[0] = "https://client.example/callback"
			config.providers[provider] = {
				client_id     = "fixture-client",
				client_secret = "fixture-secret",
			}

			s := auth.Service {
				config = &config,
				store = store(database),
				clock = {data = &clock, now_unix = provider_delay_clock},
				surf_config = conformance.fake_provider_config(&fake),
				provider_test_origin = conformance.fake_provider_origin(&fake),
			}
			assert(auth.service_init(&s))

			scope := auth.Store_Context {
				allocator = allocator,
				clock     = s.clock,
			}

			cookie := "fixture-cookie"
			hash := auth.token_hash(cookie, allocator)
			assert(
				s.store.ops.save_transaction(s.store.data, scope, {state_hash = hash, client_state = "client-state", redirect_uri = config.redirect_uris[0], code_challenge = "challenge", provider = auth.PROVIDERS[provider].name, verifier = "verifier", expires_at = clock.now + 600}).kind ==
				.Ok,
			)
			call := auth.Call {
				allocator     = allocator,
				peer_identity = "peer",
				now_unix      = clock.now,
				now_tick      = time.tick_now(),
			}

			result, failure := auth.complete_authorization(
				&s,
				call,
				{provider = auth.PROVIDERS[provider].name, cookie = cookie, state = cookie, code = "fixture-code"},
			)

			if delayed {
				testing.expect(t, failure.kind != .None && result.login.code == "")
			} else {
				testing.expect(t, failure.kind == .None && result.login.kind == .Code && result.login.code != "")
			}

			row: i64
			found, e := db.query_one(database, "SELECT COUNT(*) FROM accounts;", nil, &row, decode_count)
			testing.expect(t, e.kind == .None && found && row == (0 if delayed else 1))
			found, e = db.query_one(database, "SELECT COUNT(*) FROM authorization_codes;", nil, &row, decode_count)
			testing.expect(t, e.kind == .None && found && row == (0 if delayed else 1))
		}
	}
}
