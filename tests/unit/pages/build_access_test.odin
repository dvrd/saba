package saba_pages_test

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import core "shared:saba/core"
import modules "shared:saba/modules"
import pages "shared:saba/pages"

// A build file is served only to a request that a page using it would serve.
// The sign-in page has no authorize, so its files and the code it shares with
// the desk go to anyone. The desk's own files, the one it imports dynamically
// included, go only to a signed-in request, and only to the browser's cache.
@(test)
build_files_go_only_to_whoever_may_open_their_page :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "saba-build-access-test-*", context.allocator)
	assert(err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	work := fmt.tprintf("%s/modules", dir)
	assert(os.make_directory(work) == nil)
	write :: proc(root, name, source: string) {
		assert(os.write_entire_file(fmt.tprintf("%s/%s", root, name), source) == nil)
	}
	write(work, "shared.js", "export const greet = () => 'hello'; globalThis.sharedMark = 'shared-text'")
	write(
		work,
		"sign-in.jsx",
		"import {greet} from './shared.js'; globalThis.signInMark = 'sign-in-text'; export const title = 'Sign in'; export default function App() {return <main>{greet()}</main>}",
	)
	write(
		work,
		"desk.jsx",
		"import {greet} from './shared.js'; export const later = () => import('./ledger.js'); globalThis.later = later; globalThis.deskMark = 'desk-text'; export const title = 'Desk'; export default function App() {return <main>{greet()}</main>}",
	)
	write(work, "ledger.js", "globalThis.ledgerMark = 'ledger-text'; export default 1")
	mount := pages.Page_Mount {
		templates = {
			pages = {
				{
					path = "/sign-in",
					variants = {{language = "en", module_url = "/ui/sign-in.js", source_file = fmt.tprintf("%s/sign-in.jsx", work), recovery_label = "Reload"}},
				},
				{
					path = "/desk",
					variants = {{language = "en", module_url = "/ui/desk.js", source_file = fmt.tprintf("%s/desk.jsx", work), recovery_label = "Reload"}},
					authorize = proc(_: rawptr, request: ^core.Request) -> (core.Response, bool) {
						if core.header_value(request, "Cookie") != "session=1" {
							return core.make_response(request, .See_Other, {{"Location", "/sign-in"}}), false
						}
						return {}, true
					},
				},
			},
		},
	}
	mods, mods_ok := modules.prepare_module_mounts({{directory = work, prefix = "/ui/"}}, allocator)
	if !testing.expect(t, mods_ok, "module mount failed") {
		return
	}
	cache, ok := pages.prepare_pages(mount, false, allocator, mods)
	if !testing.expect(t, ok, "build failed") {
		return
	}
	get :: proc(cache: pages.Page_Cache, path: string, signed_in: bool, allocator: mem.Allocator) -> core.Response {
		request := core.Request {
			method    = "GET",
			path      = path,
			allocator = allocator,
		}
		if signed_in {
			request.headers = {{"Cookie", "session=1"}}
		}
		response, matched := pages.serve_build_asset(&request, cache)
		assert(matched)
		return response
	}
	holding :: proc(cache: pages.Page_Cache, text: string) -> string {
		for url, file in cache.build.files {
			if strings.contains(string(file.body), text) {
				return url
			}
		}
		return ""
	}
	sign_in, desk, ledger, shared := holding(cache, "sign-in-text"), holding(cache, "desk-text"), holding(cache, "ledger-text"), holding(cache, "shared-text")
	if !testing.expectf(t, sign_in != "" && desk != "" && ledger != "" && shared != "", "files: %s %s %s %s", sign_in, desk, ledger, shared) {
		return
	}
	testing.expect(t, ledger != desk && shared != desk && shared != sign_in, "each module should have its own file")

	for url in ([]string{sign_in, shared}) {
		for signed_in in ([]bool{false, true}) {
			response := get(cache, url, signed_in, allocator)
			testing.expectf(t, response.status == .OK, "%s answered %v", url, response.status)
			testing.expect_value(t, field(response, "Cache-Control"), "public, max-age=31536000, immutable")
		}
	}
	for url in ([]string{desk, ledger}) {
		refused := get(cache, url, false, allocator)
		testing.expectf(t, refused.status == .Not_Found, "%s answered %v without a session", url, refused.status)
		testing.expect_value(t, field(refused, "Cache-Control"), "no-store")
		testing.expect(t, !strings.contains(string(refused.body), "text"))
		served := get(cache, url, true, allocator)
		testing.expectf(t, served.status == .OK, "%s answered %v with a session", url, served.status)
		testing.expect_value(t, field(served, "Cache-Control"), "private, max-age=31536000, immutable")
	}
	// Saba's own stylesheet holds no application code and goes to anyone.
	sheet := get(cache, fmt.tprintf("%s%s%s", pages.BUILD_PATH, cache.build.id, pages.RECOVERY_STYLESHEET_PATH), false, allocator)
	testing.expect_value(t, sheet.status, core.HTTP_Status.OK)
}
