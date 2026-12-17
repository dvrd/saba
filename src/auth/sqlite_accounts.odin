package saba_auth

import auth "shared:auth/core"
import db "shared:kakunou"

// A request that reauthenticated before a concurrent reset/revocation must not
// regain authority afterward. Re-check its session and password snapshot under
// the mutation transaction's database lock.
check_proof :: proc(database: ^db.SQLite_DB, proof: auth.Account_Proof, now: i64) -> Outcome {
	if proof.reauth_until < 0 || (proof.reauth_until > 0 && now > proof.reauth_until) {
		return {kind = .Not_Found}
	}

	session: Session_Record
	found, outcome := fetch_session(database, proof.token_hash, &session)
	if outcome.kind != .Ok {
		return outcome
	}
	if !found ||
	   session.id != proof.session_id ||
	   session.account_id != proof.account_id ||
	   session.expires_at <= now ||
	   session.last_seen_at + SESSION_IDLE_SECONDS <= now {
		return {kind = .Not_Found}
	}

	account, exists, read := find_account_by_id(database, proof.account_id)
	if read.kind != .Ok {
		return read
	}
	if !exists || !bytes_equal(account.password_hash, proof.password_hash) {
		return {kind = .Not_Found}
	}

	return {}
}

mutate_account :: proc(
	database: ^db.SQLite_DB,
	proof: auth.Account_Proof,
	action, value: string,
	initial_now: i64,
	clock := auth.Clock{},
) -> (
	outcome: Outcome,
) {
	now: i64
	now, outcome = begin_at(database, initial_now, clock)
	if outcome.kind != .Ok {
		return
	}
	committed := false
	defer if !committed {
		rollback(database)
	}
	outcome = check_proof(database, proof, now)
	if outcome.kind != .Ok {
		return
	}
	switch action {
	case "password":
		hashed, bind := one_text(value)

		if bind.kind != .Ok {
			outcome = bind
			return
		}

		outcome = write_row(database, "UPDATE accounts SET password_hash=? WHERE id=?;", {hashed, proof.account_id})
	case "delete":
		outcome = write_row(
			database,
			"DELETE FROM users WHERE id=(SELECT user_id FROM accounts WHERE id=?);",
			{proof.account_id},
		)
	case "logout_all":
	// The credential revocation below also invalidates outstanding login links.
	case "unlink":
		provider, bind := one_text(value)

		if bind.kind != .Ok {
			outcome = bind
			return
		}

		account, _, read := find_account_by_id(database, proof.account_id)

		if read.kind != .Ok {
			outcome = read
			return
		}

		remaining: i64
		_, outcome = fetch(
			database,
			"SELECT COUNT(*) FROM identities WHERE account_id=? AND provider<>?;",
			{proof.account_id, provider},
			&remaining,
			decode_count,
		)
		if outcome.kind != .Ok {
			return
		}

		if account.password_hash == "" && remaining == 0 {
			outcome = {
				kind = .Conflict,
			}

			return
		}

		outcome = write_row(
			database,
			"DELETE FROM identities WHERE account_id=? AND provider=?;",
			{proof.account_id, provider},
		)
	case:
		outcome = {
			kind = .Not_Found,
		}
	}
	if outcome.kind != .Ok {
		return
	}
	outcome = revoke_account_credentials(database, proof.account_id)
	if outcome.kind != .Ok {
		return
	}
	outcome = commit(database)
	committed = true
	return
}

decode_count :: proc(stmt: ^db.SQLite_Statement, output: ^i64) -> db.Database_Error {
	value, err := db.column_int(stmt, 0)
	output^ = value

	return err
}

create_password_account :: proc(
	database: ^db.SQLite_DB,
	email, password_hash: string,
	initial_now: i64,
	clock := auth.Clock{},
) -> (
	account_id, user_id: i64,
	outcome: Outcome,
) {
	now: i64
	now, outcome = begin_at(database, initial_now, clock)
	if outcome.kind != .Ok {
		return
	}
	committed := false
	defer if !committed {
		rollback(database)
	}

	found: bool
	_, found, outcome = find_account_by_email(database, email)
	if outcome.kind != .Ok {
		return
	}
	if found {
		outcome = {
			kind = .Conflict,
		}

		return
	}

	user_id, outcome = insert_user(database, now)
	if outcome.kind != .Ok {
		return
	}
	account_id, outcome = insert_account(database, user_id, email, password_hash, now)
	if outcome.kind != .Ok {
		if constraint_text(outcome, "accounts.email") || constraint_text(outcome, "accounts.user_id") {
			outcome = {
				kind = .Conflict,
			}
		}

		return
	}
	outcome = commit(database)
	committed = true
	return
}

find_account_by_email :: proc(
	database: ^db.SQLite_DB,
	email: string,
) -> (
	account: Account_Row,
	found: bool,
	outcome: Outcome,
) {
	value, bind := one_text(email)
	if bind.kind != .Ok {
		outcome = bind
		return
	}

	found, outcome = fetch(
		database,
		"SELECT id, user_id, email, password_hash, COALESCE(email_verified_at,0) FROM accounts WHERE email = ?;",
		{value},
		&account,
		decode_account,
	)
	return
}

find_account_by_id :: proc(database: ^db.SQLite_DB, id: i64) -> (account: Account_Row, found: bool, outcome: Outcome) {
	found, outcome = fetch(
		database,
		"SELECT id, user_id, email, password_hash, COALESCE(email_verified_at,0) FROM accounts WHERE id = ?;",
		{id},
		&account,
		decode_account,
	)

	return
}

insert_user :: proc(database: ^db.SQLite_DB, now: i64) -> (id: i64, outcome: Outcome) {
	outcome = write_row(database, "INSERT INTO users (created_at) VALUES (?);", {now})
	if outcome.kind != .Ok {
		return
	}
	id = db.last_insert_rowid(database)

	if id == 0 {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Execution_Failed, "Could not read the new user id"),
		}
	}

	return
}

insert_account :: proc(
	database: ^db.SQLite_DB,
	user_id: i64,
	email, password_hash: string,
	now: i64,
) -> (
	id: i64,
	outcome: Outcome,
) {
	email_value, hash_value, bind := optional_texts(email, password_hash)
	if bind.kind != .Ok {
		outcome = bind
		return
	}
	outcome = write_row(
		database,
		"INSERT INTO accounts (user_id, email, password_hash, created_at) VALUES (?, ?, ?, ?);",
		{user_id, email_value, hash_value, now},
	)
	if outcome.kind != .Ok {
		return
	}
	id = db.last_insert_rowid(database)
	if id == 0 {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Execution_Failed, "Could not read the new account id"),
		}
	}
	return
}

decode_account :: proc(statement: ^db.SQLite_Statement, row: ^Account_Row) -> db.Database_Error {
	id, err := db.column_int(statement, 0)
	if err.kind != .None {
		return err
	}

	user_id: i64
	user_id, err = db.column_int(statement, 1)
	if err.kind != .None {
		return err
	}

	email, _, email_err := db.column_text_optional(statement, 2, context.temp_allocator)
	if email_err.kind != .None {
		return email_err
	}

	password_hash, _, hash_err := db.column_text_optional(statement, 3, context.temp_allocator)
	if hash_err.kind != .None {
		return hash_err
	}

	verified_at, verified_err := db.column_int(statement, 4)
	if verified_err.kind != .None {
		return verified_err
	}
	row^ = {
		id            = id,
		verified_at   = verified_at,
		user_id       = user_id,
		email         = email,
		password_hash = password_hash,
	}

	return {}
}

account_providers :: proc(database: ^db.SQLite_DB, id: i64) -> (result: [Provider]bool, outcome: Outcome) {
	names, error := db.query_many(
		database,
		"SELECT DISTINCT provider FROM identities WHERE account_id=?;",
		{id},
		decode_provider_name,
	)

	if error.kind != .None {
		return {}, {kind = .Failed, err = error}
	}

	for name in names {
		provider, known := auth.provider_from_name(name)

		if known {
			result[provider] = true
		}
	}

	return result, {}
}

decode_provider_name :: proc(statement: ^db.SQLite_Statement, name: ^string) -> db.Database_Error {
	text, error := db.column_text(statement, 0, context.temp_allocator)
	name^ = text

	return error
}
list_sessions :: proc(database: ^db.SQLite_DB, input: auth.List_Sessions_Input) -> ([]Active_Session, Outcome) {
	rows, error := db.query_many(
		database,
		"SELECT id,created_at,last_seen_at,expires_at,id=? FROM sessions WHERE account_id=? AND expires_at>? AND last_seen_at>? ORDER BY last_seen_at DESC LIMIT 100;",
		{input.current_id, input.account_id, input.now, input.now - SESSION_IDLE_SECONDS},
		decode_active_session,
	)

	if error.kind != .None {
		return nil, {kind = .Failed, err = error}
	}

	return rows, {}
}

Email_Token_Row :: struct {
	id, account_id, expires_at, created_at: i64,
	email:                                  string,
}

issue_email_token :: proc(
	database: ^db.SQLite_DB,
	account_id: i64,
	email, purpose: string,
	initial_now: i64,
	proof := auth.Account_Proof{},
	clock := auth.Clock{},
) -> (
	token: string,
	outcome: Outcome,
) {
	now: i64
	now, outcome = begin_at(database, initial_now, clock)
	if outcome.kind != .Ok {
		return
	}
	committed := false
	defer if !committed {
		rollback(database)
	}
	if purpose == "email_change" {
		if proof.account_id != account_id {
			outcome = {
				kind = .Not_Found,
			}

			return
		}

		outcome = check_proof(database, proof, now)
		if outcome.kind != .Ok {
			return
		}
	}
	email_text, purpose_text, bind := two_text(email, purpose)
	if bind.kind != .Ok {
		outcome = bind
		return
	}
	existing: Email_Token_Row
	found: bool
	found, outcome = fetch(
		database,
		"SELECT id,account_id,email,expires_at,created_at FROM email_tokens WHERE account_id=? AND purpose=? AND created_at>? LIMIT 1;",
		{account_id, purpose_text, now - 60},
		&existing,
		decode_email_token,
	)
	if outcome.kind != .Ok {
		return
	}
	if found && existing.email == email && existing.expires_at > now {
		outcome = commit(database)
		committed = true
		return // A one-minute resend cooldown prevents mailbox flooding.
	}
	raw, generated := random_token()
	if !generated {
		outcome = {
			kind = .Failed,
			err  = db.make_error(.Allocation_Failed, "Could not generate email token"),
		}

		return
	}
	hash, hashed := one_text(token_hash(raw))
	if hashed.kind != .Ok {
		outcome = hashed
		return
	}
	outcome = write_row(
		database,
		"DELETE FROM email_tokens WHERE account_id=? AND purpose=?;",
		{account_id, purpose_text},
	)
	if outcome.kind != .Ok {
		return
	}
	lifetime: i64 = 900
	if purpose == "verify" {
		lifetime = 86400
	}
	if purpose == "magic" {
		lifetime = 600
	}
	outcome = write_row(
		database,
		"INSERT INTO email_tokens(account_id,email,purpose,token_hash,expires_at,created_at) VALUES(?,?,?,?,?,?);",
		{account_id, email_text, purpose_text, hash, now + lifetime, now},
	)
	if outcome.kind != .Ok {
		return
	}
	outcome = commit(database)
	committed = true
	if outcome.kind == .Ok {
		token = raw
	}
	return
}

revoke_account_credentials :: proc(database: ^db.SQLite_DB, account_id: i64) -> Outcome {
	// Call only inside the surrounding account mutation transaction.
	for sql in ([]cstring {
			"DELETE FROM sessions WHERE account_id=?;",
			"DELETE FROM authorization_codes WHERE account_id=?;",
			"DELETE FROM pending_links WHERE account_id=?;",
			"DELETE FROM email_tokens WHERE account_id=?;",
		}) {
		outcome := write_row(database, sql, {account_id})
		if outcome.kind != .Ok {
			return outcome
		}
	}

	return {}
}

redeem_email_token :: proc(
	database: ^db.SQLite_DB,
	raw, purpose, password_hash: string,
	initial_now: i64,
	clock := auth.Clock{},
) -> (
	session: Session_Record,
	token: string,
	outcome: Outcome,
) {
	now: i64
	now, outcome = begin_at(database, initial_now, clock)
	if outcome.kind != .Ok {
		return
	}
	committed := false
	defer if !committed {
		rollback(database)
	}
	hash, purpose_text, bind := two_text(token_hash(raw), purpose)
	if bind.kind != .Ok {
		outcome = bind
		return
	}
	row: Email_Token_Row
	found: bool
	found, outcome = fetch(
		database,
		"SELECT id,account_id,email,expires_at,created_at FROM email_tokens WHERE token_hash=? AND purpose=?;",
		{hash, purpose_text},
		&row,
		decode_email_token,
	)
	if outcome.kind != .Ok {
		return
	}
	if !found || row.expires_at <= now {
		outcome = {
			kind = .Not_Found,
		}

		return
	}
	account, account_found, read := find_account_by_id(database, row.account_id)
	if read.kind != .Ok {
		outcome = read
		return
	}
	if !account_found || (purpose != "email_change" && account.email != row.email) {
		outcome = {
			kind = .Not_Found,
		}

		return
	}
	outcome = write_row(database, "DELETE FROM email_tokens WHERE id=?;", {row.id})
	if outcome.kind != .Ok {
		return
	}
	if purpose == "email_change" {
		email, email_bind := one_text(row.email)

		if email_bind.kind != .Ok {
			outcome = email_bind
			return
		}

		outcome = write_row(
			database,
			"UPDATE accounts SET email=?,email_verified_at=? WHERE id=?;",
			{email, now, row.account_id},
		)

		if constraint_text(outcome, "accounts.email") {
			outcome = {
				kind = .Conflict,
			}
		}

		if outcome.kind != .Ok {
			return
		}
		outcome = revoke_account_credentials(database, row.account_id)
	} else {
		outcome = write_row(database, "UPDATE accounts SET email_verified_at=? WHERE id=?;", {now, row.account_id})
		if outcome.kind != .Ok {
			return
		}

		if purpose == "reset" {
			if password_hash == "" {
				outcome = {
					kind = .Not_Found,
				}

				return
			}

			hashed, hash_bind := one_text(password_hash)

			if hash_bind.kind != .Ok {
				outcome = hash_bind
				return
			}

			outcome = write_row(database, "UPDATE accounts SET password_hash=? WHERE id=?;", {hashed, row.account_id})
			if outcome.kind != .Ok {
				return
			}
			outcome = revoke_account_credentials(database, row.account_id)
		} else if purpose == "magic" {
			// The UPDATE above verified the address at now; reuse the row read
			// earlier instead of reading the account a second time.
			account.verified_at = now
			session, token, outcome = insert_account_session(database, account, now)
		}
	}
	if outcome.kind != .Ok {
		return
	}
	outcome = commit(database)
	committed = true
	return
}

decode_email_token :: proc(stmt: ^db.SQLite_Statement, row: ^Email_Token_Row) -> db.Database_Error {
	id, e1 := db.column_int(stmt, 0)
	if e1.kind != .None {
		return e1
	}
	account, e2 := db.column_int(stmt, 1)
	if e2.kind != .None {
		return e2
	}
	email, e3 := db.column_text(stmt, 2, context.temp_allocator)
	if e3.kind != .None {
		return e3
	}
	expires, e4 := db.column_int(stmt, 3)
	if e4.kind != .None {
		return e4
	}
	created, e5 := db.column_int(stmt, 4)
	if e5.kind != .None {
		return e5
	}
	row^ = {
		id         = id,
		account_id = account,
		email      = email,
		expires_at = expires,
		created_at = created,
	}

	return {}
}
