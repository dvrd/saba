package saba_auth
import auth "shared:auth/core"
import "core:mem"
import "core:testing"
import "core:time"
import db "shared:kakunou"

Provider_Delay :: struct {
	now:            i64,
	delayed, apple: bool,
}
provider_delay_clock :: proc(data: rawptr) -> i64 {
	return (cast(^Provider_Delay)data).now
}
provider_delay_http :: proc(data: rawptr, input: auth.HTTP_Request, _: mem.Allocator) -> (int, []u8, bool) {
	p := cast(^Provider_Delay)data

	if p.apple {
		if input.url == auth.APPLE_KEYS_URL {
			if p.delayed {
				p.now = 1_700_000_005
			}; return 200, transmute([]u8)string(#load("../../tests/fixtures/auth/apple_jwks.json")), true
		}

		assert(input.url == auth.PROVIDERS[.Apple].token_url)
		return 200, transmute([]u8)string(#load("../../tests/fixtures/auth/apple_token.json")), true
	}

	if input.url == auth.PROVIDERS[.Google].token_url {
		return 200, transmute([]u8)string(`{"access_token":"offline-fixture"}`), true
	}

	assert(input.url == "https://www.googleapis.com/oauth2/v3/userinfo")

	if p.delayed {
		p.now += 601
	}

	return 200,
		transmute([]u8)string(`{"sub":"fixture-subject","email":"fixture@example.test","email_verified":true}`),
		true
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
				apple   = apple,
			}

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
				http = {data = &clock, exchange = provider_delay_http},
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
