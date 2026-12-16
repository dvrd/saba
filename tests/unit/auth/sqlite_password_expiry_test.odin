package saba_auth
import auth "shared:auth/core"
import "core:mem"
import "core:testing"
import "core:time"
import db "shared:kakunou"

Password_Clock_Advance :: struct {
	backing:         mem.Allocator,
	now:             ^i64,
	armed, advanced: bool,
}
@(thread_local)
password_test_state: ^Password_Clock_Advance
password_test_find_account :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	id: i64,
) -> (
	auth.Account_Row,
	bool,
	auth.Store_Outcome,
) {
	row, found, result := port_find_account_by_id(data, scope, id)
	if password_test_state != nil {
		password_test_state.armed = true
	}
	return row, found, result
}
password_test_allocator :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]u8,
	mem.Allocator_Error,
) {
	state := cast(^Password_Clock_Advance)data
	if state.armed && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		state.armed = false
		state.advanced = true
		state.now^ += auth.SESSION_SECONDS + 1
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}
@(test)
password_reauthentication_cannot_authorize_after_expensive_work_expires_session :: proc(t: ^testing.T) {
	database := fixture_database()
	defer db.close(database)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	now: i64 = 1_700_000_000
	hashed, ok := auth.hash_password("a correct long fixture password", allocator)
	assert(ok)
	scope := fixture_scope(&now, allocator)
	s := store(database)
	id, _, created := s.ops.create_password_account(
		s.data,
		scope,
		{email = "password@example.test", password_hash = hashed, now = now},
	); assert(created.kind == .Ok)
	_, token, made := s.ops.create_session(s.data, scope, {account_id = id, password_snapshot = hashed, now = now})
	assert(made.kind == .Ok)
	state := Password_Clock_Advance {
		backing = allocator,
		now     = &now,
	}

	password_test_state = &state
	defer password_test_state = nil
	ops := STORE_OPS
	ops.find_account_by_id = password_test_find_account
	config := auth.Config {
		public_origin = "https://app.example.test",
	}; service := auth.Service {
		config = &config,
		store = {data = database, ops = &ops},
		clock = scope.clock,
	}
	assert(auth.service_init(&service))

	call := auth.Call {
		allocator = {procedure = password_test_allocator, data = &state},
		peer_identity = "peer",
		now_unix = now,
		now_tick = time.tick_now(),
	}

	failure := auth.mutate_account(&service, call, token, "a correct long fixture password", .Delete, "DELETE")
	testing.expect(t, state.advanced, "clock advanced between account snapshot and password verification")
	testing.expect_value(t, failure.kind, .Unauthorized)
	_, found, result := s.ops.find_account_by_id(s.data, scope, id)
	testing.expect(t, result.kind == .Ok && found, "expired proof must not delete account")
}
