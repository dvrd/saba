package saba_auth

import auth "shared:auth/core"
import strings "core:strings"
import "core:time"
import db "shared:kakunou"

store :: proc(database: ^db.SQLite_DB) -> auth.Store {
	if database == nil {
		return {}
	}

	return {data = database, ops = &STORE_OPS}
}
convert_outcome :: proc(o: Outcome) -> auth.Store_Outcome {
	return {kind = o.kind, driver_code = i32(o.err.sqlite_code)}
}
STORE_OPS := auth.Store_Ops {
	create_password_account = port_create_password_account,
	find_account_by_email   = port_find_account_by_email,
	find_account_by_id      = port_find_account_by_id,
	account_providers       = port_account_providers,
	mutate_account          = port_mutate_account,
	create_session          = port_create_session,
	find_session            = port_find_session,
	delete_session          = port_delete_session,
	list_sessions           = port_list_sessions,
	revoke_owned_session    = port_revoke_owned_session,
	issue_email_token       = port_issue_email_token,
	redeem_email_token      = port_redeem_email_token,
	save_transaction        = port_save_transaction,
	load_transaction        = port_load_transaction,
	delete_transaction      = port_delete_transaction,
	complete_provider_login = port_complete_provider_login,
	redeem_authorization    = port_redeem_authorization,
	attach_identity         = port_attach_identity,
	cleanup_expired         = port_cleanup_expired,
}

// Every port fails closed on a missing database, allocator or clock, points
// context.temp_allocator (which the row decoders allocate from) at the caller's
// allocator, and returns empty outputs on any failure.
port_ready :: proc(data: rawptr, scope: auth.Store_Context) -> bool {
	return data != nil && scope.allocator.procedure != nil && scope.clock.now_unix != nil
}

port_create_password_account :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Create_Account_Input,
) -> (
	i64,
	i64,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return 0, 0, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	account_id, user_id, outcome := create_password_account(
		cast(^db.SQLite_DB)data,
		input.email,
		input.password_hash,
		input.now,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return 0, 0, convert_outcome(outcome)
	}
	return account_id, user_id, convert_outcome(outcome)
}

port_find_account_by_email :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	email: string,
) -> (
	auth.Account_Row,
	bool,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, false, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	account, found, outcome := find_account_by_email(cast(^db.SQLite_DB)data, email)
	if outcome.kind != .Ok {
		return {}, false, convert_outcome(outcome)
	}
	return account, found, convert_outcome(outcome)
}

port_find_account_by_id :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	id: i64,
) -> (
	auth.Account_Row,
	bool,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, false, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	account, found, outcome := find_account_by_id(cast(^db.SQLite_DB)data, id)
	if outcome.kind != .Ok {
		return {}, false, convert_outcome(outcome)
	}
	return account, found, convert_outcome(outcome)
}

port_account_providers :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	id: i64,
) -> (
	[auth.Provider]bool,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	providers, outcome := account_providers(cast(^db.SQLite_DB)data, id)
	if outcome.kind != .Ok {
		return {}, convert_outcome(outcome)
	}
	return providers, convert_outcome(outcome)
}

port_mutate_account :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Mutate_Account_Input,
) -> auth.Store_Outcome {
	action := auth.account_action_text(input.action)
	if !port_ready(data, scope) || action == "" {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	return convert_outcome(
		mutate_account(cast(^db.SQLite_DB)data, input.proof, action, input.value, input.now, scope.clock),
	)
}

port_create_session :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Create_Session_Input,
) -> (
	auth.Session_Record,
	string,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, "", {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	session, token, outcome := create_session(
		cast(^db.SQLite_DB)data,
		input.account_id,
		input.now,
		input.password_snapshot,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return {}, "", convert_outcome(outcome)
	}
	return session, token, convert_outcome(outcome)
}

port_find_session :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Find_Session_Input,
) -> (
	auth.Session_Record,
	bool,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, false, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	session, found, outcome := find_session(cast(^db.SQLite_DB)data, input.token_hash, input.now, scope.clock)
	if outcome.kind != .Ok {
		return {}, false, convert_outcome(outcome)
	}
	return session, found, convert_outcome(outcome)
}

port_delete_session :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Delete_Session_Input,
) -> auth.Store_Outcome {
	if !port_ready(data, scope) {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	return convert_outcome(delete_session(cast(^db.SQLite_DB)data, input.id, input.now, input.token_hash, scope.clock))
}

port_list_sessions :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.List_Sessions_Input,
) -> (
	[]auth.Active_Session,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return nil, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	sessions, outcome := list_sessions(cast(^db.SQLite_DB)data, input)
	if outcome.kind != .Ok {
		return nil, convert_outcome(outcome)
	}
	return sessions, convert_outcome(outcome)
}

port_revoke_owned_session :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Revoke_Session_Input,
) -> auth.Store_Outcome {
	if !port_ready(data, scope) {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	return convert_outcome(
		revoke_owned_session(cast(^db.SQLite_DB)data, input.proof, input.id, input.now, scope.clock),
	)
}

port_issue_email_token :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Issue_Token_Input,
) -> (
	string,
	auth.Store_Outcome,
) {
	purpose := auth.token_purpose_text(input.purpose)
	if !port_ready(data, scope) || purpose == "" {
		return "", {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	token, outcome := issue_email_token(
		cast(^db.SQLite_DB)data,
		input.account_id,
		input.email,
		purpose,
		input.now,
		input.proof,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return "", convert_outcome(outcome)
	}
	return token, convert_outcome(outcome)
}

port_redeem_email_token :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Redeem_Token_Input,
) -> (
	auth.Session_Record,
	string,
	auth.Store_Outcome,
) {
	purpose := auth.token_purpose_text(input.purpose)
	if !port_ready(data, scope) || purpose == "" {
		return {}, "", {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	session, token, outcome := redeem_email_token(
		cast(^db.SQLite_DB)data,
		input.raw,
		purpose,
		input.password_hash,
		input.now,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return {}, "", convert_outcome(outcome)
	}
	return session, token, convert_outcome(outcome)
}

port_save_transaction :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Save_Transaction_Input,
) -> auth.Store_Outcome {
	if !port_ready(data, scope) {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	return convert_outcome(
		save_transaction(
			cast(^db.SQLite_DB)data,
			input.state_hash,
			input.client_state,
			input.redirect_uri,
			input.code_challenge,
			input.provider,
			input.verifier,
			input.expires_at,
		),
	)
}

port_load_transaction :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	state_hash: string,
) -> (
	auth.Transaction_Row,
	bool,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, false, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	row, found, outcome := load_transaction(cast(^db.SQLite_DB)data, state_hash)
	if outcome.kind != .Ok {
		return {}, false, convert_outcome(outcome)
	}
	return row, found, convert_outcome(outcome)
}

port_delete_transaction :: proc(data: rawptr, scope: auth.Store_Context, state_hash: string) -> auth.Store_Outcome {
	if !port_ready(data, scope) {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator

	return convert_outcome(delete_transaction(cast(^db.SQLite_DB)data, state_hash))
}

port_complete_provider_login :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Provider_Login_Input,
) -> (
	auth.Login_Result,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	login, outcome := complete_provider_login(
		cast(^db.SQLite_DB)data,
		input.state_hash,
		input.provider,
		input.subject,
		input.email,
		input.verified,
		input.client_id,
		input.cookie_hash,
		input.now,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return {}, convert_outcome(outcome)
	}
	return login, convert_outcome(outcome)
}

port_redeem_authorization :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Redeem_Authorization_Input,
) -> (
	auth.Session_Record,
	string,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, "", {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	session, token, outcome := redeem_authorization(
		cast(^db.SQLite_DB)data,
		input.code_hash,
		input.client_id,
		input.redirect_uri,
		input.challenge,
		input.now,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return {}, "", convert_outcome(outcome)
	}
	return session, token, convert_outcome(outcome)
}

port_attach_identity :: proc(
	data: rawptr,
	scope: auth.Store_Context,
	input: auth.Attach_Identity_Input,
) -> (
	auth.Attach_Result,
	auth.Store_Outcome,
) {
	if !port_ready(data, scope) {
		return {}, {kind = .Failed}
	}
	context.temp_allocator = scope.allocator
	attached, outcome := attach_identity(
		cast(^db.SQLite_DB)data,
		input.account_id,
		input.provider,
		input.subject,
		input.state_hash,
		input.cookie_hash,
		input.now,
		input.open_session,
		input.proof,
		scope.clock,
	)
	if outcome.kind != .Ok {
		return {}, convert_outcome(outcome)
	}
	return attached, convert_outcome(outcome)
}

port_cleanup_expired :: proc(data: rawptr, scope: auth.Store_Context, now: i64) -> auth.Store_Outcome {
	if !port_ready(data, scope) {
		return {kind = .Failed}
	}
	context.temp_allocator = scope.allocator

	return convert_outcome(cleanup_expired(cast(^db.SQLite_DB)data, now, scope.clock))
}

Outcome :: struct {
	kind: Store_Kind,
	err:  db.Database_Error,
}

commit :: proc(database: ^db.SQLite_DB) -> (outcome: Outcome) {
	err := db.commit_transaction(database)

	if err.kind != .None {
		outcome = {
			kind = .Failed,
			err  = err,
		}
	}

	return
}

rollback :: proc(database: ^db.SQLite_DB) {
	db.rollback_transaction(database)
}

// Takes the write lock, then reads the clock: a caller that waited for the lock
// must not act on the timestamp it captured before waiting. Without a clock the
// caller's time stands. On failure no transaction is left open.
begin_at :: proc(database: ^db.SQLite_DB, initial_now: i64, clock: auth.Clock) -> (now: i64, outcome: Outcome) {
	return begin_with(database, initial_now, clock, db.begin_immediate(database))
}

// Same clock contract as begin_at, in a plain read transaction: no write lock.
begin_read_at :: proc(database: ^db.SQLite_DB, initial_now: i64, clock: auth.Clock) -> (now: i64, outcome: Outcome) {
	return begin_with(database, initial_now, clock, db.begin_read(database))
}

begin_with :: proc(
	database: ^db.SQLite_DB,
	initial_now: i64,
	clock: auth.Clock,
	err: db.Database_Error,
) -> (
	now: i64,
	outcome: Outcome,
) {
	if err.kind != .None {
		outcome = {
			kind = .Failed,
			err  = err,
		}

		return
	}

	now = initial_now
	if clock.now_unix == nil {
		return
	}
	now = clock.now_unix(clock.data)

	if now <= 0 {
		rollback(database)
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Execution_Failed, "Invalid auth clock"),
		}
	}

	return
}

write_row :: proc(database: ^db.SQLite_DB, sql: cstring, parameters: []db.SQLite_Value) -> Outcome {
	err := db.insert(database, sql, parameters)
	if err.kind != .None {
		return {kind = .Failed, err = err}
	}

	return {}
}

fetch :: proc(
	database: ^db.SQLite_DB,
	sql: cstring,
	parameters: []db.SQLite_Value,
	output: ^$T,
	decode: proc(statement: ^db.SQLite_Statement, output: ^T) -> db.Database_Error,
) -> (
	found: bool,
	outcome: Outcome,
) {
	err: db.Database_Error
	found, err = db.query_one(database, sql, parameters, output, decode)
	if err.kind != .None {
		outcome = {
			kind = .Failed,
			err  = err,
		}
	}
	return
}

one_text :: proc(value: string) -> (text: cstring, outcome: Outcome) {
	if strings.contains_rune(value, 0) || value == "" {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Execution_Failed, "SQL text is empty"),
		}

		return
	}

	pointer, err := strings.clone_to_cstring(value, context.temp_allocator)

	if err != nil {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Allocation_Failed, "Could not copy SQL text", allocator_error = err),
		}

		return
	}

	text = pointer

	return
}

two_text :: proc(left, right: string) -> (first, second: cstring, outcome: Outcome) {
	first, outcome = one_text(left)
	if outcome.kind != .Ok {
		return
	}
	second, outcome = one_text(right)

	return
}

optional_texts :: proc(left, right: string) -> (first, second: db.SQLite_Value, outcome: Outcome) {
	first = cstring(nil)
	second = cstring(nil)

	if left != "" {
		pointer, bind := one_text(left)

		if bind.kind != .Ok {
			outcome = bind
			return
		}

		first = pointer
	}

	if right != "" {
		pointer, bind := one_text(right)

		if bind.kind != .Ok {
			outcome = bind
			return
		}

		second = pointer
	}

	return
}

texts :: proc(values: ..string) -> (bound: [6]db.SQLite_Value, outcome: Outcome) {
	if len(values) > len(bound) {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Execution_Failed, "Too many SQL values"),
		}

		return
	}

	for value, index in values {
		pointer, bind := one_text(value)

		if bind.kind != .Ok {
			outcome = bind
			return
		}

		bound[index] = pointer
	}

	return
}

constraint_text :: proc(outcome: Outcome, text: string) -> bool {
	diagnostic := outcome.err

	return(
		outcome.kind == .Failed &&
		outcome.err.sqlite_code == .CONSTRAINT &&
		strings.contains(db.error_message(&diagnostic), text) \
	)
}

Provider :: auth.Provider
Account_Row :: auth.Account_Row
Session_Record :: auth.Session_Record
Transaction_Row :: auth.Transaction_Row
Login_Result :: auth.Login_Result
Attach_Result :: auth.Attach_Result
Code_Row :: auth.Code_Row
Pending_Row :: auth.Pending_Row
Identity_Account :: auth.Identity_Account
Active_Session :: auth.Active_Session
Store_Kind :: auth.Store_Kind
OAUTH_SECONDS :: auth.OAUTH_SECONDS
SESSION_SECONDS :: auth.SESSION_SECONDS
SESSION_IDLE_SECONDS :: auth.SESSION_IDLE_SECONDS
bytes_equal :: auth.bytes_equal
random_token :: proc() -> (string, bool) {
	return auth.random_token(context.temp_allocator)
}
token_hash :: proc(token: string) -> string {
	return auth.token_hash(token, context.temp_allocator)
}
unix_now :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

// users is the person. accounts is that person's single login (user_id is unique).
// Email and the password live on the account. Identities and sessions point at the account.
init_schema :: proc(database: ^db.SQLite_DB) -> (err: db.Database_Error) {
	err = db.execute_sql(database, "PRAGMA busy_timeout = 5000;")
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "users",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "created_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "accounts",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "user_id", data_type = .Integer, not_null = true, unique = true},
				{name = "email", data_type = .Text, unique = true},
				{name = "password_hash", data_type = .Text},
				{name = "created_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "identities",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "account_id", data_type = .Integer, not_null = true},
				{name = "provider", data_type = .Text, not_null = true},
				{name = "subject", data_type = .Text, not_null = true},
				{name = "email", data_type = .Text},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "sessions",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "account_id", data_type = .Integer, not_null = true},
				{name = "token_hash", data_type = .Text, not_null = true, unique = true},
				{name = "expires_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "oauth_transactions",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "state_hash", data_type = .Text, not_null = true, unique = true},
				{name = "client_state", data_type = .Text, not_null = true},
				{name = "redirect_uri", data_type = .Text, not_null = true},
				{name = "code_challenge", data_type = .Text, not_null = true},
				{name = "provider", data_type = .Text, not_null = true},
				{name = "verifier", data_type = .Text, not_null = true},
				{name = "expires_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "authorization_codes",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "code_hash", data_type = .Text, not_null = true, unique = true},
				{name = "client_id", data_type = .Text, not_null = true},
				{name = "redirect_uri", data_type = .Text, not_null = true},
				{name = "code_challenge", data_type = .Text, not_null = true},
				{name = "account_id", data_type = .Integer, not_null = true},
				{name = "expires_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = db.create_table(
		database,
		{
			name = "pending_links",
			columns = {
				{name = "id", data_type = .Integer, primary_key = true},
				{name = "state_hash", data_type = .Text, not_null = true, unique = true},
				{name = "cookie_hash", data_type = .Text, not_null = true},
				{name = "account_id", data_type = .Integer, not_null = true},
				{name = "provider", data_type = .Text, not_null = true},
				{name = "subject", data_type = .Text, not_null = true},
				{name = "expires_at", data_type = .Integer, not_null = true},
			},
		},
	)
	if err.kind != .None {
		return
	}

	err = migrate(database)

	return
}

// The initial schema predates version tracking. Rebuild its related tables once
// so both existing and new databases receive the same foreign keys and columns.
AUTH_MIGRATION_1 :: `
CREATE TABLE accounts_next (
 id INTEGER PRIMARY KEY,
 user_id INTEGER NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
 email TEXT UNIQUE,
 password_hash TEXT,
 created_at INTEGER NOT NULL,
 email_verified_at INTEGER
);
INSERT INTO accounts_next SELECT a.id, a.user_id, a.email, a.password_hash, a.created_at,
 CASE WHEN EXISTS (SELECT 1 FROM identities i WHERE i.account_id=a.id AND i.email=a.email)
 THEN a.created_at ELSE NULL END FROM accounts a;
CREATE TABLE identities_next (
 id INTEGER PRIMARY KEY,
 account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
 provider TEXT NOT NULL CHECK(provider IN ('google','apple','github','twitter')),
 subject TEXT NOT NULL,
 email TEXT,
 UNIQUE(provider, subject)
);
INSERT INTO identities_next SELECT id,account_id,provider,subject,email FROM identities;
CREATE TABLE sessions_next (
 id INTEGER PRIMARY KEY,
 account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
 token_hash TEXT NOT NULL UNIQUE CHECK(length(token_hash)=64),
 expires_at INTEGER NOT NULL,
 created_at INTEGER NOT NULL,
 last_seen_at INTEGER NOT NULL
);
INSERT INTO sessions_next SELECT id,account_id,token_hash,expires_at,
 MAX(0,expires_at-2592000),MAX(0,expires_at-2592000) FROM sessions;
CREATE TABLE authorization_codes_next (
 id INTEGER PRIMARY KEY,
 code_hash TEXT NOT NULL UNIQUE,
 client_id TEXT NOT NULL,
 redirect_uri TEXT NOT NULL,
 code_challenge TEXT NOT NULL,
 account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
 expires_at INTEGER NOT NULL
);
INSERT INTO authorization_codes_next SELECT * FROM authorization_codes;
CREATE TABLE pending_links_next (
 id INTEGER PRIMARY KEY,
 state_hash TEXT NOT NULL UNIQUE,
 cookie_hash TEXT NOT NULL,
 account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
 provider TEXT NOT NULL,
 subject TEXT NOT NULL,
 expires_at INTEGER NOT NULL
);
INSERT INTO pending_links_next SELECT * FROM pending_links;
DROP TABLE pending_links;
DROP TABLE authorization_codes;
DROP TABLE sessions;
DROP TABLE identities;
DROP TABLE accounts;
ALTER TABLE accounts_next RENAME TO accounts;
ALTER TABLE identities_next RENAME TO identities;
ALTER TABLE sessions_next RENAME TO sessions;
ALTER TABLE authorization_codes_next RENAME TO authorization_codes;
ALTER TABLE pending_links_next RENAME TO pending_links;
CREATE TABLE email_tokens (
 id INTEGER PRIMARY KEY,
 account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
 email TEXT NOT NULL,
 purpose TEXT NOT NULL CHECK(purpose IN ('verify','magic','reset','email_change')),
 token_hash TEXT NOT NULL UNIQUE CHECK(length(token_hash)=64),
 expires_at INTEGER NOT NULL,
 created_at INTEGER NOT NULL
);
CREATE INDEX sessions_account ON sessions(account_id);
CREATE INDEX sessions_expiry ON sessions(expires_at);
CREATE INDEX sessions_idle ON sessions(last_seen_at);
CREATE INDEX email_tokens_expiry ON email_tokens(expires_at);
CREATE INDEX oauth_transactions_expiry ON oauth_transactions(expires_at);
CREATE INDEX authorization_codes_expiry ON authorization_codes(expires_at);
CREATE INDEX pending_links_expiry ON pending_links(expires_at);
`

migrate :: proc(database: ^db.SQLite_DB) -> db.Database_Error {
	err := db.execute_sql(
		database,
		"CREATE TABLE IF NOT EXISTS auth_migrations (version INTEGER PRIMARY KEY, applied_at INTEGER NOT NULL);",
	)
	if err.kind != .None {
		return err
	}
	// SQLite requires this outside the rebuild transaction. Re-enable on every exit.
	err = db.execute_sql(database, "PRAGMA foreign_keys=OFF;")
	if err.kind != .None {
		return err
	}
	defer _ = db.execute_sql(database, "PRAGMA foreign_keys=ON;")
	err = db.begin_immediate(database)
	if err.kind != .None {
		return err
	}
	committed := false
	defer if !committed {
		db.rollback_transaction(database)
	}
	version: i64
	decode_version :: proc(stmt: ^db.SQLite_Statement, value: ^i64) -> db.Database_Error {
		n, error := db.column_int(stmt, 0)
		value^ = n
		return error
	}

	_, read := db.query_one(
		database,
		"SELECT COALESCE(MAX(version),0) FROM auth_migrations;",
		nil,
		&version,
		decode_version,
	)
	if read.kind != .None {
		return read
	}
	if version > 1 {
		return db.make_error(.Execution_Failed, "Auth schema is newer than this application")
	}

	if version == 0 {
		err = db.execute_sql(database, AUTH_MIGRATION_1)
		if err.kind != .None {
			return err
		}
		err = db.insert(database, "INSERT INTO auth_migrations(version,applied_at) VALUES(1,?);", {unix_now()})
		if err.kind != .None {
			return err
		}
	}

	// Reject existing corruption without discarding accounts or orphaned rows.
	violations: i64
	_, checked := db.query_one(
		database,
		"SELECT COUNT(*) FROM pragma_foreign_key_check;",
		nil,
		&violations,
		decode_version,
	)
	if checked.kind != .None {
		return checked
	}
	if violations != 0 {
		return db.make_error(.Execution_Failed, "Auth migration found orphaned records")
	}
	err = db.commit_transaction(database)
	committed = true // commit_transaction releases its lock on success and failure.

	return err
}

cleanup_expired :: proc(database: ^db.SQLite_DB, initial_now: i64, clock := auth.Clock{}) -> (outcome: Outcome) {
	now: i64
	now, outcome = begin_at(database, initial_now, clock)
	if outcome.kind != .Ok {
		return
	}
	committed := false
	defer if !committed {
		rollback(database)
	}
	// Bounded batches keep cleanup from monopolizing the shared connection.
	for sql in ([]cstring {
			"DELETE FROM email_tokens WHERE id IN (SELECT id FROM email_tokens WHERE expires_at<=? LIMIT 1000);",
			"DELETE FROM oauth_transactions WHERE id IN (SELECT id FROM oauth_transactions WHERE expires_at<=? LIMIT 1000);",
			"DELETE FROM authorization_codes WHERE id IN (SELECT id FROM authorization_codes WHERE expires_at<=? LIMIT 1000);",
			"DELETE FROM pending_links WHERE id IN (SELECT id FROM pending_links WHERE expires_at<=? LIMIT 1000);",
			"DELETE FROM sessions WHERE id IN (SELECT id FROM sessions WHERE expires_at<=? LIMIT 1000);",
		}) {
		outcome = write_row(database, sql, {now})
		if outcome.kind != .Ok {
			return
		}
	}

	outcome = write_row(
		database,
		"DELETE FROM sessions WHERE id IN (SELECT id FROM sessions WHERE last_seen_at<=? LIMIT 1000);",
		{now - SESSION_IDLE_SECONDS},
	)
	if outcome.kind != .Ok {
		return
	}
	outcome = commit(database)
	committed = true

	return
}
