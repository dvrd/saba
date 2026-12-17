package saba_auth
import conformance "shared:auth/conformance"
import auth "shared:auth/core"
import "base:intrinsics"
import "core:mem"
import "core:testing"
import db "shared:kakunou"

fixture_clock :: proc(data: rawptr) -> i64 {
	return intrinsics.atomic_load(cast(^i64)data)
}
fixture_database :: proc() -> ^db.SQLite_DB {
	database: ^db.SQLite_DB
	assert(db.open(&database, ":memory:").kind == .None)
	assert(init_schema(database).kind == .None)

	return database
}
fixture_scope :: proc(now: ^i64, allocator: mem.Allocator) -> auth.Store_Context {
	return {allocator = allocator, clock = {data = now, now_unix = fixture_clock}}
}

@(test)
typed_store_passes_reusable_nineteen_operation_contract :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	now: i64 = 1_700_000_000
	conformance.verify_store(t, store(database), fixture_scope(&now, mem.dynamic_arena_allocator(&arena)))
}

@(test)
typed_ports_rollback_partial_provider_writes_and_sanitize_failed_outputs :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	now: i64 = 1_700_000_000
	scope := fixture_scope(&now, mem.dynamic_arena_allocator(&arena))
	s := store(database)
	assert(
		s.ops.save_transaction(s.data, scope, {state_hash = "rollback", client_state = "state", redirect_uri = "https://client.example/callback", code_challenge = "challenge", provider = "google", verifier = "verifier", expires_at = now + 600}).kind ==
		.Ok,
	)
	assert(
		db.execute_sql(database, "CREATE TRIGGER fail_auth_user BEFORE INSERT ON users BEGIN SELECT RAISE(ABORT,'fixture failure'); END;").kind ==
		.None,
	)
	result, failed := s.ops.complete_provider_login(
		s.data,
		scope,
		{
			state_hash = "rollback",
			provider = "google",
			subject = "subject",
			email = "new@example.test",
			verified = true,
			client_id = "client",
			cookie_hash = "rollback",
			now = now,
		},
	)
	testing.expect(t, failed.kind == .Failed && result.account_id == 0 && result.code == "" && result.kind == .Missing)
	_, found, read := s.ops.load_transaction(s.data, scope, "rollback")
	testing.expect(t, read.kind == .Ok && found, "consumed transaction was rolled back")
	assert(db.execute_sql(database, "DROP TRIGGER fail_auth_user;").kind == .None)
	result, failed = s.ops.complete_provider_login(
		s.data,
		scope,
		{
			state_hash = "rollback",
			provider = "google",
			subject = "subject",
			email = "new@example.test",
			verified = true,
			client_id = "client",
			cookie_hash = "rollback",
			now = now,
		},
	)
	testing.expect(t, failed.kind == .Ok && result.kind == .Code)
}

@(test)
typed_ports_do_not_return_session_or_token_when_commit_fails :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	now: i64 = 1_700_000_000
	scope := fixture_scope(&now, mem.dynamic_arena_allocator(&arena))
	s := store(database)
	id, _, created := s.ops.create_password_account(
		s.data,
		scope,
		{email = "commit@example.test", password_hash = "hash", now = now},
	); assert(created.kind == .Ok)
	assert(
		db.execute_sql(database, "CREATE TABLE auth_commit_probe (session_id INTEGER, missing_user INTEGER REFERENCES users(id) DEFERRABLE INITIALLY DEFERRED); CREATE TRIGGER fail_auth_commit AFTER INSERT ON sessions BEGIN INSERT INTO auth_commit_probe VALUES(NEW.id,-999); END;").kind ==
		.None,
	)
	row, token, failed := s.ops.create_session(s.data, scope, {account_id = id, password_snapshot = "hash", now = now})
	testing.expect(t, failed.kind == .Failed && row.id == 0 && token == "")
	assert(db.execute_sql(database, "DROP TRIGGER fail_auth_commit;").kind == .None)
	rows, listed := s.ops.list_sessions(s.data, scope, {account_id = id, now = now})
	testing.expect(t, listed.kind == .Ok && len(rows) == 0)
}
