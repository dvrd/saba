package saba_assets

import compress "shared:async/compress"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

encoding_text :: proc(count: int, allocator: mem.Allocator) -> []u8 {
	phrase := "Saba serves each prepared asset from the representation that fits the client. "
	data, error := make([]u8, count, allocator)
	assert(error == nil)

	for index in 0 ..< count {
		data[index] = phrase[index % len(phrase)]
	}

	return data
}

encoding_field :: proc(response: Response, name: string) -> (string, bool) {
	for header in response.headers {
		if strings.equal_fold(header.name, name) {
			return header.value, true
		}
	}

	return "", false
}

encoding_decode_brotli :: proc(t: ^testing.T, packed, expected: []u8) {
	output: [dynamic]u8
	defer delete(output)
	testing.expect_value(t, compress.brotli_decompress(&output, packed, expected_output_size = len(expected)), nil)
	testing.expect(t, string(output[:]) == string(expected))
}

encoding_decode_gzip :: proc(t: ^testing.T, packed, expected: []u8) {
	output: [dynamic]u8
	defer delete(output)
	testing.expect_value(t, deflate.decompress_gzip(&output, packed, options = {max_output_size = len(expected)}), nil)
	testing.expect(t, string(output[:]) == string(expected))
}

@(test)
prepared_representation_stores_smaller_variants_with_their_own_tags :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	plain := encoding_text(16384, allocator)
	prepared, retained := prepare_encoded_representation(plain, "text/html; charset=utf-8", allocator)
	identity := string(prepared.tag[:])

	testing.expect(t, prepared.prepared)
	testing.expect(t, len(prepared.brotli.body) > 0 && len(prepared.brotli.body) < len(plain))
	testing.expect(t, len(prepared.gzip.body) > 0 && len(prepared.gzip.body) < len(plain))
	testing.expect_value(t, retained, len(prepared.brotli.body) + len(prepared.gzip.body))
	// Brotli level 11 beats the fast gzip stream on text.
	testing.expect(t, len(prepared.brotli.body) <= len(prepared.gzip.body))
	encoding_decode_brotli(t, prepared.brotli.body, plain)
	encoding_decode_gzip(t, prepared.gzip.body, plain)
	testing.expect_value(t, string(prepared.brotli.tag[:prepared.brotli.tag_len]), fmt.tprintf("%s-br\"", identity[:65]))
	testing.expect_value(t, string(prepared.gzip.tag[:prepared.gzip.tag_len]), fmt.tprintf("%s-gzip\"", identity[:65]))
	testing.expect_value(t, prepared.tag, prepare_representation(plain, "text/html").tag)

	// Too small, not compressible, or incompressible bytes keep identity only.
	tiny, _ := prepare_encoded_representation(plain[:512], "text/html", allocator)
	testing.expect(t, tiny.prepared && tiny.brotli.body == nil && tiny.gzip.body == nil)
	image, _ := prepare_encoded_representation(plain, "image/png", allocator)
	testing.expect(t, image.brotli.body == nil && image.gzip.body == nil)
	noise := make([]u8, 4096, allocator)
	state := u32(88172645)

	for &value in noise {
		state ~= state << 13
		state ~= state >> 17
		state ~= state << 5
		value = u8(state)
	}

	random, random_retained := prepare_encoded_representation(noise, "text/plain", allocator)
	testing.expect(t, random.brotli.body == nil && random.gzip.body == nil)
	testing.expect_value(t, random_retained, 0)

	// The byte budget bounds what is retained: too small for either variant.
	limited, limited_retained := prepare_encoded_representation(plain, "text/html", allocator, 8)
	testing.expect(t, limited.brotli.body == nil && limited.gzip.body == nil)
	testing.expect_value(t, limited_retained, 0)

	// Brotli is kept first and its bytes count against what gzip may use.
	brotli_only, brotli_retained := prepare_encoded_representation(
		plain,
		"text/html",
		allocator,
		len(prepared.brotli.body) + len(prepared.gzip.body) - 1,
	)
	testing.expect(t, brotli_only.brotli.body != nil && brotli_only.gzip.body == nil)
	testing.expect_value(t, brotli_retained, len(prepared.brotli.body))
}

@(test)
prepared_representation_negotiates_per_request_and_keeps_tags_per_variant :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	plain := encoding_text(16384, allocator)
	prepared, _ := prepare_encoded_representation(plain, "text/html; charset=utf-8", allocator)
	identity_tag := string(prepared.tag[:])
	brotli_tag := string(prepared.brotli.tag[:prepared.brotli.tag_len])
	gzip_tag := string(prepared.gzip.tag[:prepared.gzip.tag_len])

	for item in ([]struct {
			accept:   string,
			coding:   string,
			tag:      string,
			body:     []u8,
		} {
			{"br", "br", brotli_tag, prepared.brotli.body},
			{"gzip, br", "br", brotli_tag, prepared.brotli.body},
			{"gzip", "gzip", gzip_tag, prepared.gzip.body},
			{"br;q=0.2, gzip;q=0.9", "gzip", gzip_tag, prepared.gzip.body},
			{"deflate", "", identity_tag, plain},
			{"br;q=0, gzip;q=0", "", identity_tag, plain},
			{"", "", identity_tag, plain},
		}) {
		request := Request {
			allocator = allocator,
			method    = "GET",
			headers   = {{"Accept-Encoding", item.accept}} if item.accept != "" else nil,
		}

		response := prepared_representation_response(&request, &prepared)
		testing.expect_value(t, response.status, .OK)
		testing.expect(t, response.uncoded)
		coding, encoded := encoding_field(response, "Content-Encoding")
		testing.expect_value(t, encoded, item.coding != "")
		testing.expect_value(t, coding, item.coding)
		tag, _ := encoding_field(response, "ETag")
		testing.expect_value(t, tag, item.tag)
		vary, varied := encoding_field(response, "Vary")
		testing.expect(t, varied && vary == "Accept-Encoding")
		testing.expect(t, raw_data(response.body) == raw_data(item.body) && len(response.body) == len(item.body))
		content_type, _ := encoding_field(response, "Content-Type")
		testing.expect_value(t, content_type, "text/html; charset=utf-8")
	}

	// Conditional requests compare against the selected representation only.
	request := Request {
		allocator = allocator,
		method    = "GET",
		headers   = {{"Accept-Encoding", "br"}, {"If-None-Match", brotli_tag}},
	}

	unchanged := prepared_representation_response(&request, &prepared)
	testing.expect_value(t, unchanged.status, .Not_Modified)
	testing.expect_value(t, len(unchanged.body), 0)
	tag, _ := encoding_field(unchanged, "ETag")
	vary, varied := encoding_field(unchanged, "Vary")
	testing.expect_value(t, tag, brotli_tag)
	testing.expect(t, varied && vary == "Accept-Encoding")
	_, encoded := encoding_field(unchanged, "Content-Encoding")
	testing.expect(t, !encoded)

	request.headers = {{"Accept-Encoding", "br"}, {"If-None-Match", identity_tag}}
	other := prepared_representation_response(&request, &prepared)
	testing.expect_value(t, other.status, .OK)
	request.headers = {{"Accept-Encoding", "gzip"}, {"If-None-Match", brotli_tag}}
	crossed := prepared_representation_response(&request, &prepared)
	testing.expect_value(t, crossed.status, .OK)
	request.method = "HEAD"
	request.headers = {{"Accept-Encoding", "br"}}
	head := prepared_representation_response(&request, &prepared)
	tag, _ = encoding_field(head, "ETag")
	testing.expect_value(t, tag, brotli_tag)

	// Without variants the response is unchanged: type, policy, validator and nosniff; no Vary.
	plain_only := prepare_representation(plain[:64], "text/plain")
	request.method = "GET"
	request.headers = {{"Accept-Encoding", "br, gzip"}}
	identity := prepared_representation_response(&request, &plain_only)
	testing.expect_value(t, len(identity.headers), 4)
	testing.expect(t, !identity.uncoded)
	_, varied = encoding_field(identity, "Vary")
	testing.expect(t, !varied)
}

@(test)
asset_mounts_precompress_text_once_and_release_the_variants :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	text := encoding_text(20000, context.allocator)
	defer delete(text)
	asset_test_write(directory, "app.js", string(text))
	asset_test_write(directory, "small.js", "x = 1;")
	asset_test_write(directory, "logo.png", string(text))
	caches, error := prepare_assets_bounded({{directory = directory}}, {}, context.allocator)
	testing.expect_value(t, error.kind, Asset_Error_Kind.None)
	defer destroy_assets(&caches, context.allocator)
	script := caches[0].files["app.js"]
	testing.expect(t, script.prepared && script.brotli.body != nil && script.gzip.body != nil)
	testing.expect(t, caches[0].files["small.js"].brotli.body == nil)
	testing.expect(t, caches[0].files["logo.png"].brotli.body == nil)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	request := Request {
		allocator = mem.dynamic_arena_allocator(&arena),
		method    = "GET",
		path      = "/assets/app.js",
		headers   = {{"Accept-Encoding", "br"}},
	}

	response, matched := serve_assets(&request, caches)
	testing.expect(t, matched)
	coding, _ := encoding_field(response, "Content-Encoding")
	testing.expect_value(t, coding, "br")
	encoding_decode_brotli(t, response.body, text)
	again, _ := serve_assets(&request, caches)
	testing.expect(t, raw_data(response.body) == raw_data(again.body))

	// The total byte limit also bounds the retained variants: they are skipped,
	// never an error, once the identity bytes use up the allowance.
	tight, limited := prepare_assets_bounded({{directory = directory}}, {max_total_bytes = 2 * len(text) + 16}, context.allocator)
	testing.expect_value(t, limited.kind, Asset_Error_Kind.None)
	defer destroy_assets(&tight, context.allocator)
	testing.expect(t, tight[0].files["app.js"].prepared)
	testing.expect(t, tight[0].files["app.js"].brotli.body == nil && tight[0].files["app.js"].gzip.body == nil)
}

// Variants only ever use bytes left after every identity body is counted, so
// the outcome does not depend on the order a directory is read.
@(test)
asset_mounts_count_every_identity_body_before_any_variant :: proc(t: ^testing.T) {
	directory := asset_test_directory()
	defer delete(directory)
	defer os.remove_all(directory)
	text := encoding_text(4000, context.allocator)
	defer delete(text)
	names := []string{"a.js", "b.js", "c.js", "d.js", "e.js", "f.js"}
	files := make([]Embedded_File, len(names), context.allocator)
	defer delete(files)

	for name, index in names {
		asset_test_write(directory, name, string(text))
		files[index] = {name, text}
	}

	exact := len(names) * len(text)

	for mount in ([]Asset_Mount{{directory = directory}, {files = files}}) {
		caches, error := prepare_assets_bounded({mount}, {max_total_bytes = exact}, context.allocator)
		testing.expect_value(t, error.kind, Asset_Error_Kind.None)
		defer destroy_assets(&caches, context.allocator)

		if error.kind != .None || len(caches) != 1 {
			return
		}

		testing.expect_value(t, len(caches[0].files), len(names))

		for name in names {
			file := caches[0].files[name]
			testing.expect(t, file.prepared)
			testing.expect(t, file.brotli.body == nil && file.gzip.body == nil)
		}
	}
}

@(test)
asset_mounts_give_spare_bytes_to_the_first_file_in_sorted_order :: proc(t: ^testing.T) {
	text := encoding_text(4000, context.allocator)
	defer delete(text)
	names := []string{"f.js", "e.js", "d.js", "c.js", "b.js", "a.js"}
	files := make([]Embedded_File, len(names), context.allocator)
	defer delete(files)

	for name, index in names {
		files[index] = {name, text}
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	unlimited, unlimited_error := prepare_assets_bounded({{files = files}}, {}, allocator)
	testing.expect_value(t, unlimited_error.kind, Asset_Error_Kind.None)
	first := unlimited[0].files["a.js"]
	variants := len(first.brotli.body) + len(first.gzip.body)
	testing.expect(t, variants > 0)

	caches, error := prepare_assets_bounded({{files = files}}, {max_total_bytes = len(names) * len(text) + variants}, context.allocator)
	testing.expect_value(t, error.kind, Asset_Error_Kind.None)
	defer destroy_assets(&caches, context.allocator)

	for name in names {
		file := caches[0].files[name]
		kept := file.brotli.body != nil || file.gzip.body != nil
		testing.expect_value(t, kept, name == "a.js")
	}
}

@(test)
prepared_batch_keeps_what_one_at_a_time_keeps :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	COUNT :: 24
	sequential, batched: [COUNT]Prepared_Representation
	pointers: [COUNT]^Prepared_Representation
	for index in 0 ..< COUNT {
		// Mixed sizes, including bodies too small to encode and an image.
		body := encoding_text(256 + index * 1500, allocator)
		content_type := "image/png" if index == 5 else "text/javascript"
		sequential[index] = prepare_representation(body, content_type)
		batched[index] = sequential[index]
		pointers[index] = &batched[index]
	}
	unlimited := 0
	for &prepared in sequential {
		unlimited += prepare_variants(&prepared, allocator)
	}
	// A budget that runs out partway through the list.
	budget := unlimited / 2
	for &prepared in sequential {
		prepared.brotli, prepared.gzip = {}, {}
	}
	expected := 0
	for &prepared in sequential {
		expected += prepare_variants(&prepared, allocator, budget - expected)
	}
	retained := prepare_variants_batch(pointers[:], allocator, budget)
	testing.expect_value(t, retained, expected)
	testing.expect(t, retained <= budget && retained > 0)
	for index in 0 ..< COUNT {
		want, got := sequential[index], batched[index]
		testing.expectf(t, string(want.brotli.body) == string(got.brotli.body), "brotli %d differs", index)
		testing.expectf(t, string(want.gzip.body) == string(got.gzip.body), "gzip %d differs", index)
		if got.brotli.body != nil {
			encoding_decode_brotli(t, got.brotli.body, got.body)
		}
	}
	testing.expect_value(t, prepare_variants_batch(nil, allocator), 0)
}

@(test)
encoding_cache_reuses_only_what_decodes_to_the_body :: proc(t: ^testing.T) {
	directory, made := os.make_directory_temp("", "saba-encoding-cache-*", context.allocator)
	if !testing.expect(t, made == nil) {
		return
	}
	defer delete(directory)
	defer os.remove_all(directory)
	// Entries untouched longer than the maximum age leave at the next start.
	expired := fmt.tprintf("%s/%s.gz", directory, strings.repeat("0", 64, context.temp_allocator))
	testing.expect(t, os.write_entire_file(expired, "old") == nil)
	long_ago := time.time_add(time.now(), -ENCODING_CACHE_MAX_AGE - time.Hour)
	testing.expect(t, os.change_times(expired, long_ago, long_ago) == nil)
	testing.expect(t, set_encoding_cache(directory))
	defer set_encoding_cache("")
	testing.expect(t, !os.exists(expired), "an expired entry was kept")

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	allocator := mem.dynamic_arena_allocator(&arena)
	body := encoding_text(20000, allocator)
	prepare :: proc(body: []u8, allocator: mem.Allocator) -> Prepared_Representation {
		prepared := prepare_representation(body, "text/javascript")
		pointer := &prepared
		prepare_variants_batch({pointer}, allocator)
		return prepared
	}
	first := prepare(body, allocator)
	digest := string(first.tag[1:65])
	brotli_path := fmt.tprintf("%s/%s.br11", directory, digest)
	gzip_path := fmt.tprintf("%s/%s.gz", directory, digest)
	stored, read := os.read_entire_file(brotli_path, allocator)
	testing.expect(t, read == nil && string(stored) == string(first.brotli.body), "the Brotli encoding was not stored")
	testing.expect(t, os.exists(gzip_path), "the gzip encoding was not stored")

	// A different stream that decodes to the same body is what a start uses.
	planted: [dynamic]u8
	defer delete(planted)
	testing.expect_value(t, compress.brotli_compress(&planted, body, compress.Brotli_Level(1)), nil)
	testing.expect(t, string(planted[:]) != string(first.brotli.body))
	testing.expect(t, os.write_entire_file(brotli_path, planted[:]) == nil)
	reused := prepare(body, allocator)
	testing.expect(t, string(reused.brotli.body) == string(planted[:]), "a valid cached encoding was not used")

	// One that does not decode to the body is replaced and never served.
	other := encoding_text(20001, allocator)
	wrong: [dynamic]u8
	defer delete(wrong)
	testing.expect_value(t, compress.brotli_compress(&wrong, other[1:], compress.Brotli_Level(5)), nil)
	testing.expect(t, os.write_entire_file(brotli_path, wrong[:]) == nil)
	testing.expect(t, os.write_entire_file(gzip_path, "not gzip at all") == nil)
	repaired := prepare(body, allocator)
	testing.expect(t, string(repaired.brotli.body) == string(first.brotli.body), "a foreign encoding was served")
	encoding_decode_gzip(t, repaired.gzip.body, body)
	again, _ := os.read_entire_file(brotli_path, allocator)
	testing.expect(t, string(again) == string(first.brotli.body), "a foreign entry was not replaced")
}
