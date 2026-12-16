package saba_auth
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import db "shared:kakunou"

// A second connection holding the write lock must not block a lookup that
// writes nothing, and must block exactly the lookups that need to write.
@(test)
find_session_takes_the_write_lock_only_when_it_must_write :: proc(t: ^testing.T) {
	directory, directory_error := os.make_directory_temp("", "auth-find-session-*", context.temp_allocator)
	if !testing.expect_value(t, directory_error, nil) {
		return
	}
	defer testing.expect_value(t, os.remove_all(directory), nil)
	path := strings.clone_to_cstring(fmt.tprintf("%s/auth.sqlite", directory), context.temp_allocator)
	reader, holder: ^db.SQLite_DB
	if !testing.expect_value(t, db.open(&reader, path).kind, db.Database_Error_Kind.None) {
		return
	}
	defer db.close(reader)
	if !testing.expect_value(t, db.open(&holder, path).kind, db.Database_Error_Kind.None) {
		return
	}
	defer db.close(holder)
	testing.expect_value(t, init_schema(reader).kind, db.Database_Error_Kind.None)
	// Contended writers must fail at once instead of waiting out init_schema's timeout.
	testing.expect_value(t, db.execute_sql(reader, "PRAGMA busy_timeout = 0;").kind, db.Database_Error_Kind.None)
	now: i64 = 1_700_000_000
	id, _, created := create_password_account(reader, "read@example.test", "hash", now)
	testing.expect_value(t, created.kind, Store_Kind.Ok)
	session, bearer, made := create_session(reader, id, now, "hash")
	testing.expect_value(t, made.kind, Store_Kind.Ok)
	hashed := token_hash(bearer)

	testing.expect_value(t, db.begin_immediate(holder).kind, db.Database_Error_Kind.None)

	// Fresh row: plain read, not blocked by the foreign write lock.
	row, found, outcome := find_session(reader, hashed, now + 10)
	testing.expect_value(t, outcome.kind, Store_Kind.Ok)
	testing.expect(t, found && row.id == session.id)
	testing.expect_value(t, row.last_seen_at, now)

	// Refresh due: needs the write lock, which the other connection holds.
	_, found, outcome = find_session(reader, hashed, now + 120)
	testing.expect_value(t, outcome.kind, Store_Kind.Failed)
	testing.expect(t, !found)

	// Idle-expired row must be deleted, which also needs the write lock.
	_, found, outcome = find_session(reader, hashed, now + SESSION_IDLE_SECONDS + 1)
	testing.expect_value(t, outcome.kind, Store_Kind.Failed)
	testing.expect(t, !found)

	// Failed attempts leave no transaction open and nothing written.
	testing.expect_value(t, db.commit_transaction(holder).kind, db.Database_Error_Kind.None)
	row, found, outcome = find_session(reader, hashed, now + 10)
	testing.expect(t, outcome.kind == .Ok && found && row.last_seen_at == now)

	// Without contention the refresh is written once and then read-only again.
	row, found, outcome = find_session(reader, hashed, now + 120)
	testing.expect(t, outcome.kind == .Ok && found)
	testing.expect_value(t, row.last_seen_at, now + 120)
	row, found, outcome = find_session(reader, hashed, now + 130)
	testing.expect(t, outcome.kind == .Ok && found)
	testing.expect_value(t, row.last_seen_at, now + 120)

	// Expiry deletes the row for good.
	_, found, outcome = find_session(reader, hashed, now + SESSION_SECONDS + 1)
	testing.expect(t, outcome.kind == .Ok && !found)
	_, found, outcome = find_session(reader, hashed, now + 130)
	testing.expect(t, outcome.kind == .Ok && !found, "deleted session stays deleted")
}

@(test)
find_session_unknown_token_is_a_read_only_miss :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	_, found, outcome := find_session(database, token_hash("missing"), 1_700_000_000)
	testing.expect(t, outcome.kind == .Ok && !found)
	testing.expect_value(t, db.begin_immediate(database).kind, db.Database_Error_Kind.None)
	testing.expect_value(t, db.commit_transaction(database).kind, db.Database_Error_Kind.None)
}
