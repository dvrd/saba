package saba_auth
import auth "shared:auth/core"
import "base:intrinsics"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import db "shared:kakunou"

Redeem_Race :: struct {
	store:  auth.Store,
	clock:  auth.Clock,
	raw:    string,
	gate:   ^sync.Sema,
	result: auth.Store_Outcome,
}
@(test)
two_simultaneous_redeemers_consume_one_email_link :: proc(t: ^testing.T) {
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
		{email = "race@example.test", password_hash = "hash", now = now},
	); assert(created.kind == .Ok)
	raw, issued := s.ops.issue_email_token(
		s.data,
		scope,
		{account_id = id, email = "race@example.test", purpose = .Magic, now = now},
	); assert(issued.kind == .Ok && raw != "")
	gate: sync.Sema
	states: [2]Redeem_Race
	workers: [2]^thread.Thread

	for &state, i in states {
		state = {
			store = s,
			clock = scope.clock,
			raw   = raw,
			gate  = &gate,
		}

		workers[i] = thread.create_and_start_with_poly_data(&state, proc(state: ^Redeem_Race) {
				arena: mem.Dynamic_Arena
				mem.dynamic_arena_init(&arena)
				defer mem.dynamic_arena_destroy(&arena)
				sync.sema_wait(state.gate)
				_, _, state.result = state.store.ops.redeem_email_token(
					state.store.data,
					{allocator = mem.dynamic_arena_allocator(&arena), clock = state.clock},
					{raw = state.raw, purpose = .Magic, now = 1},
				)
			}); assert(workers[i] != nil)
	}

	sync.sema_post(&gate, 2)

	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}

	successes, missing := 0, 0

	for state in states {
		if state.result.kind == .Ok {
			successes += 1
		}; if state.result.kind == .Not_Found {
			missing += 1
		}
	}

	testing.expect(t, successes == 1 && missing == 1)
}

Wait_Kind :: enum {
	Find,
	Delete,
	Revoke,
	Issue,
	Provider,
	Code,
	Attach,
	Mutate,
}
Wait_State :: struct {
	s:          auth.Store,
	clock:      auth.Clock,
	kind:       Wait_Kind,
	entered:    sync.Sema,
	id, second: i64,
	hash, code: string,
	proof:      auth.Account_Proof,
	result:     auth.Store_Outcome,
	found:      bool,
	session:    auth.Session_Record,
	token:      string,
	login:      auth.Login_Result,
	attach:     auth.Attach_Result,
}
@(test)
expiry_authority_is_refreshed_after_waiting_for_transaction_lock :: proc(t: ^testing.T) {
	for kind in Wait_Kind {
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
			{email = "wait@example.test", password_hash = "hash", now = now},
		); assert(created.kind == .Ok)
		first, token, made := s.ops.create_session(
			s.data,
			scope,
			{account_id = id, password_snapshot = "hash", now = now},
		); assert(made.kind == .Ok)
		second, _, second_result := s.ops.create_session(
			s.data,
			scope,
			{account_id = id, password_snapshot = "hash", now = now},
		); assert(second_result.kind == .Ok)
		hash := auth.token_hash(token, scope.allocator)
		state := Wait_State {
			s = s,
			clock = scope.clock,
			kind = kind,
			id = id,
			second = second.id,
			hash = hash,
			proof = {account_id = id, session_id = first.id, token_hash = hash, password_hash = "hash"},
		}

		if kind == .Provider {
			assert(
				s.ops.save_transaction(s.data, scope, {state_hash = "wait-state", client_state = "state", redirect_uri = "https://client.example/callback", code_challenge = "challenge", provider = "google", verifier = "v", expires_at = now + 5}).kind ==
				.Ok,
			)
		}

		if kind == .Code {
			code, inserted := insert_code(database, "client", "https://client.example/callback", "challenge", id, now)
			assert(inserted.kind == .Ok)
			state.code = auth.token_hash(code, scope.allocator)
		}

		if kind == .Attach {
			assert(insert_pending(database, "cookie", id, "google", "subject", "client-state", now).kind == .Ok)
		}

		if kind == .Mutate {
			state.proof.reauth_until = now + 5
		}

		assert(db.begin_immediate(database).kind == .None)
		worker := thread.create_and_start_with_poly_data(&state, proc(p: ^Wait_State) {
			arena: mem.Dynamic_Arena
			mem.dynamic_arena_init(&arena)
			defer mem.dynamic_arena_destroy(&arena)
			scope := auth.Store_Context {
				allocator = mem.dynamic_arena_allocator(&arena),
				clock     = p.clock,
			}

			sync.sema_post(&p.entered)

			switch p.kind {
			case .Find:
				p.session, p.found, p.result = p.s.ops.find_session(p.s.data, scope, {token_hash = p.hash, now = 1})
			case .Delete:
				p.result = p.s.ops.delete_session(
					p.s.data,
					scope,
					{id = p.proof.session_id, token_hash = p.hash, now = 1},
				)
			case .Revoke:
				p.result = p.s.ops.revoke_owned_session(p.s.data, scope, {id = p.second, proof = p.proof, now = 1})
			case .Issue:
				p.token, p.result = p.s.ops.issue_email_token(
					p.s.data,
					scope,
					{
						account_id = p.id,
						email = "changed@example.test",
						purpose = .Email_Change,
						proof = p.proof,
						now = 1,
					},
				)
			case .Provider:
				p.login, p.result = p.s.ops.complete_provider_login(
					p.s.data,
					scope,
					{
						state_hash = "wait-state",
						provider = "google",
						subject = "subject",
						email = "other@example.test",
						verified = true,
						client_id = "client",
						cookie_hash = "wait-state",
						now = 1,
					},
				)
			case .Code:
				p.session, p.token, p.result = p.s.ops.redeem_authorization(
					p.s.data,
					scope,
					{
						code_hash = p.code,
						client_id = "client",
						redirect_uri = "https://client.example/callback",
						challenge = "challenge",
						now = 1,
					},
				)
			case .Attach:
				p.attach, p.result = p.s.ops.attach_identity(
					p.s.data,
					scope,
					{
						account_id = p.id,
						state_hash = auth.token_hash("client-state", scope.allocator),
						cookie_hash = "cookie",
						proof = p.proof,
						now = 1,
					},
				)
			case .Mutate:
				p.result = p.s.ops.mutate_account(
					p.s.data,
					scope,
					{proof = p.proof, action = .Delete, value = "DELETE", now = 1},
				)
			}
		}); assert(worker != nil)
		sync.sema_wait(&state.entered)
		// The main thread owns SQLite's recursive connection lock. The worker must
		// acquire it before reading the pure clock that authorizes the operation.
		time.sleep(2 * time.Millisecond)
		intrinsics.atomic_store(&now, now + (6 if kind == .Provider || kind == .Mutate else auth.SESSION_SECONDS + 1))
		assert(db.commit_transaction(database).kind == .None)
		thread.join(worker)
		thread.destroy(worker)

		if kind == .Find {
			testing.expect(t, state.result.kind == .Ok && !state.found)
		} else if kind == .Provider {
			testing.expect(t, state.result.kind == .Ok && state.login.kind == .Missing && state.login.code == "")
		} else {
			testing.expect_value(t, state.result.kind, .Not_Found)
		}

		testing.expect(t, state.token == "" && state.session.id == 0 && state.attach.token == "")
		_, exists, read := s.ops.find_account_by_id(s.data, scope, id)
		testing.expect(t, read.kind == .Ok && exists, "denied delayed mutation preserved account")
	}
}
