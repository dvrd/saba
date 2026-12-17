package saba_auth
import auth "shared:auth/core"
import "core:mem"
import "core:testing"
import db "shared:kakunou"

// The magic-link session is built from the account row read before the
// verification UPDATE, with verified_at set explicitly to the redemption time.
@(test)
magic_redemption_session_reports_the_fresh_verification :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	now: i64 = 1_700_000_000
	scope := fixture_scope(&now, mem.dynamic_arena_allocator(&arena))
	s := store(database)
	id, user, created := s.ops.create_password_account(
		s.data,
		scope,
		{email = "magic@example.test", password_hash = "hash", now = now},
	)
	assert(created.kind == .Ok)
	before, found, read := s.ops.find_account_by_id(s.data, scope, id)
	assert(read.kind == .Ok && found)
	testing.expect_value(t, before.verified_at, 0)
	raw, issued := s.ops.issue_email_token(
		s.data,
		scope,
		{account_id = id, email = "magic@example.test", purpose = .Magic, now = now},
	)
	assert(issued.kind == .Ok && raw != "")

	later := now + 30
	now = later
	session, token, redeemed := s.ops.redeem_email_token(s.data, scope, {raw = raw, purpose = .Magic, now = later})
	testing.expect_value(t, redeemed.kind, auth.Store_Kind.Ok)
	testing.expect(t, token != "")
	testing.expect(t, session.verified, "session reflects the verification it just performed")
	testing.expect_value(t, session.account_id, id)
	testing.expect_value(t, session.user_id, user)
	testing.expect_value(t, session.email, "magic@example.test")
	testing.expect_value(t, session.created_at, later)
	testing.expect_value(t, session.expires_at, later + auth.SESSION_SECONDS)

	after, _, _ := s.ops.find_account_by_id(s.data, scope, id)
	testing.expect_value(t, after.verified_at, later)
	stored, live, lookup := s.ops.find_session(
		s.data,
		scope,
		{token_hash = auth.token_hash(token, scope.allocator), now = later},
	)
	testing.expect(t, lookup.kind == .Ok && live && stored.id == session.id && stored.verified)

	_, _, replay := s.ops.redeem_email_token(s.data, scope, {raw = raw, purpose = .Magic, now = later})
	testing.expect_value(t, replay.kind, auth.Store_Kind.Not_Found)
}
