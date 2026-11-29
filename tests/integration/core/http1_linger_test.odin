package saba_core

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import budget "shared:async/budget"
import "shared:async/tls"
import tlscredentials "shared:async/tls/credentials"
import credential_store "shared:async/tls/credentials/store"

// A body the server refuses from its length alone: over the limit by a megabyte.
H1L_BODY :: H1_BODY_LIMIT + mem.Megabyte

h1l_refused_head :: proc() -> string {
	return fmt.tprintf("POST /sum HTTP/1.1\r\nHost: a\r\nContent-Length: %d\r\n\r\n", H1L_BODY)
}

// Reads one response head. The caller deletes the result.
h1l_read_head :: proc(client: net.TCP_Socket) -> [dynamic]u8 {
	received: [dynamic]u8
	chunk: [1024]u8

	for !strings.contains(string(received[:]), "\r\n\r\n") {
		count, receive_error := net.recv_tcp(client, chunk[:])
		if count > 0 {
			append(&received, ..chunk[:count])
		}
		if count == 0 || receive_error != nil {
			break
		}
	}

	return received
}

// A server identity and the roots that trust it, for the tests over TLS.
H1L_TLS :: struct {
	store:  ^credential_store.Store,
	roots:  tls.Root_Pool,
	config: TLS_Config,
}

h1l_tls_init :: proc(identity: ^H1L_TLS) {
	certificate := #load("../../tests/fixtures/tls/localhost.pem")
	credential, created := tlscredentials.create(certificate, #load("../../tests/fixtures/tls/rsa2048.pem"), {}, context.allocator)
	assert(created == .None)
	store, stored := credential_store.create({}, context.allocator)
	assert(stored.kind == .None && credential_store.replace(store, &credential).kind == .None)
	assert(tls.root_pool_parse(&identity.roots, certificate) == nil)
	identity.store = store
	identity.config = {
		store = store,
	}
}

h1l_tls_destroy :: proc(identity: ^H1L_TLS) {
	tls.root_pool_destroy(&identity.roots)
	credential_store.destroy(&identity.store)
}

@(private = "file")
h1l_alpn := [?]string{"http/1.1"}

h1l_tls_dial :: proc(identity: ^H1L_TLS, conn: ^tls.Conn, endpoint: net.Endpoint) -> bool {
	config := tls.Config {
		server_name       = "localhost",
		root_cas          = identity.roots.roots[:identity.roots.count],
		alpn_protocols    = h1l_alpn[:],
		handshake_timeout = 10 * time.Second,
	}
	if tls.dial(conn, "127.0.0.1", endpoint.port, config) != nil {
		return false
	}
	assert(tls.set_deadline(conn, time.time_add(time.now(), 30 * time.Second)) == nil)

	return true
}

// Reads one response head from a TLS connection. The caller deletes the result.
h1l_tls_read_head :: proc(conn: ^tls.Conn) -> [dynamic]u8 {
	received: [dynamic]u8
	buffer: [1024]u8

	for !strings.contains(string(received[:]), "\r\n\r\n") {
		count, read_error := tls.read(conn, buffer[:])
		if count > 0 {
			append(&received, ..buffer[:count])
		}
		if count == 0 || read_error != nil {
			break
		}
	}

	return received
}

// Connections the server holds, or -1 when it cannot say.
h1l_active :: proc(fixture: ^H1_Fixture) -> int {
	capacity, known := server_capacity(&fixture.control)

	return capacity.active if known else -1
}

// A server may answer before a request has arrived in full: a body over the
// limit is refused from its length alone. A client that reads only once it
// has sent everything is still sending then. The server used to close as soon
// as the answer was written: what the client sent next met a closed socket,
// its send failed, and it reported a broken connection where a 413 was
// waiting for it. The connection now goes on reading, and throws away what it
// reads, until the client has had its say.
@(test)
loopback_early_answer_reaches_a_client_that_keeps_sending :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	h1_send(client, h1l_refused_head())
	// The answer is written by now, and the client has not looked.
	time.sleep(100 * time.Millisecond)
	chunk := make([]u8, 64 * mem.Kilobyte)
	defer delete(chunk)
	sent := 0

	for sent < H1L_BODY {
		count, send_error := net.send_tcp(client, chunk[:min(len(chunk), H1L_BODY - sent)])
		if !testing.expectf(t, send_error == nil, "the client's send failed with %v after %d of %d body bytes", send_error, sent, H1L_BODY) {
			return
		}
		sent += count
	}

	wire := h1l_read_head(client)
	defer delete(wire)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"), "%q", string(wire[:min(len(wire), 64)]))
	testing.expect(t, strings.contains(string(wire[:]), "Connection: close\r\n"))
}

// The same over TLS, where the wait comes before the server's close_notify.
@(test)
loopback_early_answer_reaches_a_tls_client_that_keeps_sending :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	identity: H1L_TLS
	h1l_tls_init(&identity)
	defer h1l_tls_destroy(&identity)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {tls = &identity.config})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	conn := new(tls.Conn)
	defer free(conn)
	if !testing.expect(t, h1l_tls_dial(&identity, conn, endpoint), "TLS dial failed") {
		return
	}
	defer _ = tls.abort(conn)
	head := h1l_refused_head()
	written, write_error := tls.write(conn, transmute([]u8)head)
	if !testing.expect(t, write_error == nil && written == len(head)) {
		return
	}
	// The answer is written by now, and the client has not looked.
	time.sleep(100 * time.Millisecond)
	chunk := make([]u8, 64 * mem.Kilobyte)
	defer delete(chunk)
	sent := 0

	for sent < H1L_BODY {
		count, send_error := tls.write(conn, chunk[:min(len(chunk), H1L_BODY - sent)])
		if !testing.expectf(t, send_error == nil, "the client's send failed with %v after %d of %d body bytes", send_error, sent, H1L_BODY) {
			return
		}
		sent += count
	}

	wire := h1l_tls_read_head(conn)
	defer delete(wire)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"), "%q", string(wire[:min(len(wire), 64)]))
}

// The wait is for the client. One that has read its answer and closed holds
// no connection of the server for the rest of the wait.
@(test)
loopback_early_answer_wait_ends_when_the_client_closes :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	h1_send(client, h1l_refused_head())
	wire := h1l_read_head(client)
	testing.expect(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"))
	delete(wire)
	net.close(client)
	closed := time.tick_now()

	for h1l_active(&fixture) != 0 {
		if !testing.expect(t, time.tick_since(closed) < 10 * time.Second, "the connection of a client that closed was never given up") {
			return
		}
		time.sleep(time.Millisecond)
	}

	kept := time.tick_since(closed)
	testing.expectf(t, kept < HTTP1_LINGER_QUIET / 2, "the server kept the connection %v after its client had closed", kept)
}

// A client that falls silent without closing is waited for, and not for
// long: the server closes once nothing has arrived for HTTP1_LINGER_QUIET.
// The request it answered is over when the answer is written, not when the
// wait is.
@(test)
loopback_early_answer_wait_ends_when_the_client_falls_silent :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {observability = {enabled = true}})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	started := time.tick_now()
	h1_send(client, h1l_refused_head())
	wire := h1l_read_head(client)
	testing.expect(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"))
	delete(wire)

	// The request is counted as done while its connection still waits.
	counted := false
	for time.tick_since(started) < HTTP1_LINGER_QUIET / 2 {
		metrics, _ := server_metrics(&fixture.control)
		if metrics.completed == 1 {
			counted = true
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expect(t, counted, "the answered request was not counted until its connection closed")
	testing.expect_value(t, h1l_active(&fixture), 1)

	rest := h1_read_all(client)
	delete(rest)
	// The server cannot have begun to wait before the request was sent.
	waited := time.tick_since(started)
	testing.expectf(t, waited >= HTTP1_LINGER_QUIET, "the server closed %v after the request was sent", waited)
	testing.expectf(t, waited < HTTP1_LINGER_QUIET + 5 * time.Second, "the server closed only after %v", waited)
}

// Each arrival renews the wait: a client that sends slowly, for longer than
// the quiet time, is followed to the end of what it sends.
@(test)
loopback_early_answer_wait_follows_a_client_that_sends_slowly :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	started := time.tick_now()
	h1_send(client, h1l_refused_head())
	chunk := make([]u8, 64 * mem.Kilobyte)
	defer delete(chunk)

	for time.tick_since(started) < HTTP1_LINGER_QUIET + HTTP1_LINGER_QUIET / 2 {
		time.sleep(HTTP1_LINGER_QUIET / 4)
		_, send_error := net.send_tcp(client, chunk)
		if !testing.expectf(t, send_error == nil, "the client's send failed with %v, %v after its request", send_error, time.tick_since(started)) {
			return
		}
	}

	wire := h1l_read_head(client)
	defer delete(wire)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"), "%q", string(wire[:min(len(wire), 64)]))
}

// Nothing waits for a request that timed out: its client was not sending.
@(test)
loopback_timed_out_request_is_closed_without_a_wait :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {timeouts = {header = 200 * time.Millisecond}})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	h1_send(client, "POST /sum HTTP/1.1\r\nHost: a\r\n")
	wire := h1l_read_head(client)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 408"), "%q", string(wire[:min(len(wire), 64)]))
	delete(wire)
	answered := time.tick_now()
	rest := h1_read_all(client)
	delete(rest)
	kept := time.tick_since(answered)
	testing.expectf(t, kept < HTTP1_LINGER_QUIET / 2, "the server kept a timed-out connection for %v", kept)
}

@(test)
loopback_timed_out_tls_request_is_closed_without_a_wait :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	identity: H1L_TLS
	h1l_tls_init(&identity)
	defer h1l_tls_destroy(&identity)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {tls = &identity.config, timeouts = {header = 200 * time.Millisecond}})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	conn := new(tls.Conn)
	defer free(conn)
	if !testing.expect(t, h1l_tls_dial(&identity, conn, endpoint), "TLS dial failed") {
		return
	}
	defer _ = tls.abort(conn)
	head := "POST /sum HTTP/1.1\r\nHost: a\r\n"
	written, write_error := tls.write(conn, transmute([]u8)head)
	if !testing.expect(t, write_error == nil && written == len(head)) {
		return
	}
	wire := h1l_tls_read_head(conn)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 408"), "%q", string(wire[:min(len(wire), 64)]))
	delete(wire)
	answered := time.tick_now()
	// To the end of the connection.
	buffer: [64]u8
	for {
		count, read_error := tls.read(conn, buffer[:])
		if count == 0 || read_error != nil {
			break
		}
	}
	kept := time.tick_since(answered)
	testing.expectf(t, kept < HTTP1_LINGER_QUIET / 2, "the server kept a timed-out connection for %v", kept)
}

// Nor for a request that arrived in full: its client has nothing more to
// send, and a response that ends with the connection has to end at once.
@(test)
loopback_complete_request_is_closed_without_a_wait :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	started := time.tick_now()
	h1_send(client, "POST /sum HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: 3\r\n\r\nabc")
	wire := h1_read_all(client)
	defer delete(wire)
	kept := time.tick_since(started)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 200"), "%q", string(wire[:min(len(wire), 64)]))
	testing.expectf(t, kept < HTTP1_LINGER_QUIET / 2, "the server closed %v after a complete request", kept)
}

// While it waits the connection holds nothing of the request it refused: a
// chunked body that grew to the limit before it was refused is given back
// when the answer is written.
@(test)
loopback_early_answer_wait_holds_no_request_body :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	fixture: H1_Fixture
	endpoint, ready := h1_start(t, &fixture, {})
	defer h1_stop(&fixture)

	if !testing.expect(t, ready) {
		return
	}

	client := h1_dial(endpoint)
	defer net.close(client)
	h1_send(client, "POST /sum HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n")
	block := make([]u8, mem.Megabyte)
	defer delete(block)
	// One megabyte more than the limit, a megabyte to a chunk.
	for _ in 0 ..= H1_BODY_LIMIT / mem.Megabyte {
		h1_send(client, "100000\r\n")
		_, send_error := net.send_tcp(client, block)
		if !testing.expect(t, send_error == nil) {
			return
		}
		h1_send(client, "\r\n")
	}

	wire := h1l_read_head(client)
	testing.expectf(t, strings.has_prefix(string(wire[:]), "HTTP/1.1 413"), "%q", string(wire[:min(len(wire), 64)]))
	delete(wire)

	// The connection is still there, and the megabytes it had stored are not.
	testing.expect_value(t, h1l_active(&fixture), 1)
	held := u64(max(u64))
	for until := time.tick_add(time.tick_now(), HTTP1_LINGER_QUIET / 2); time.tick_diff(time.tick_now(), until) > 0; {
		view, error := budget.snapshot(fixture.control._server.resources)
		if error == .None {
			held = view.used.bytes
		}
		if held < mem.Megabyte {
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, held < mem.Megabyte, "a connection that only waits holds %d bytes", held)
	testing.expect_value(t, h1l_active(&fixture), 1)
}

// However steadily a client goes on sending, the wait has an end.
@(test)
early_answer_wait_is_bounded_for_a_client_that_never_stops :: proc(t: ^testing.T) {
	task: Connection_Task
	now := time.tick_now()
	task.transfer_stall = HTTP1_LINGER_QUIET
	// A megabyte a second, which the minimum rate alone would never cut.
	task.transfer_started = time.tick_add(now, -(HTTP1_LINGER_LIMIT - time.Second))
	task.transfer_bytes = i64((HTTP1_LINGER_LIMIT - time.Second) / time.Second) * mem.Megabyte
	left := linger_window(&task)
	testing.expectf(t, left > 0 && left <= time.Second, "a second before the limit the next wait is %v", left)

	task.transfer_started = time.tick_add(now, -HTTP1_LINGER_LIMIT)
	testing.expect(t, linger_window(&task) <= 0, "the wait went on past its limit")

	// A client that has only just begun is given the quiet time, no more.
	task.transfer_started = now
	task.transfer_bytes = 0
	left = linger_window(&task)
	testing.expectf(t, left > HTTP1_LINGER_QUIET / 2 && left <= HTTP1_LINGER_QUIET, "the first wait is %v", left)
}
