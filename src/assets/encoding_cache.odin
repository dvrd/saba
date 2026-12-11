package saba_assets

import core "../core"
import rt "base:runtime"
import "core:compress/deflate"
import "core:crypto"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"
import compress "shared:async/compress"

// Prepared Brotli and gzip encodings kept across restarts, so a start whose
// content did not change does not compress it again. One file per body, coding
// and level, named by the body's SHA-256. A file is used only after it decodes
// to exactly the body, so a damaged or foreign file costs a recompression and
// is replaced; it is never served.
@(private)
encoding_cache_directory: string

// A file nobody has written or read for this long is removed at the next start.
ENCODING_CACHE_MAX_AGE :: 30 * 24 * time.Hour
@(private)
ENCODING_CACHE_STAGING :: ".staging"

// Selects the directory, created if missing, and removes expired entries.
// Empty turns the cache off. Call it before preparing, not while serving.
set_encoding_cache :: proc(directory: string) -> bool {
	heap := rt.heap_allocator()
	if encoding_cache_directory != "" {
		delete(encoding_cache_directory, heap)
		encoding_cache_directory = ""
	}
	if directory == "" {
		return true
	}
	if err := os.make_directory_all(directory); err != nil && !os.is_dir(directory) {
		log.errorf("Could not create encoding cache directory %s: %v", directory, err)
		return false
	}
	handle, open_err := os.open(directory)
	if open_err != nil {
		log.errorf("Could not open encoding cache directory %s: %v", directory, open_err)
		return false
	}
	defer os.close(handle)
	entries, list_err := os.read_directory(handle, -1, context.temp_allocator)
	if list_err != nil {
		log.errorf("Could not list encoding cache directory %s: %v", directory, list_err)
		return false
	}
	now := time.now()
	for entry in entries {
		if entry.type != .Regular || !encoding_cache_name(entry.name) {
			continue
		}
		if time.diff(entry.modification_time, now) > ENCODING_CACHE_MAX_AGE {
			_ = os.remove(entry.fullpath)
		}
	}
	encoding_cache_directory = strings.clone(directory, heap)
	return true
}

@(private)
encoding_cache_name :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".gz") || strings.contains(name, ".br") || strings.has_suffix(name, ENCODING_CACHE_STAGING)
}

@(private)
encoding_cache_path :: proc(coding: core.Content_Coding, digest: string, level: compress.Brotli_Level) -> string {
	heap := rt.heap_allocator()
	if coding == .Brotli {
		return fmt.aprintf("%s/%s.br%d", encoding_cache_directory, digest, int(level), allocator = heap)
	}
	return fmt.aprintf("%s/%s.gz", encoding_cache_directory, digest, allocator = heap)
}

// The cached encoding of `body`, heap-owned, or nil. Safe on any thread.
@(private)
cached_encoding :: proc(coding: core.Content_Coding, digest: string, level: compress.Brotli_Level, body: []u8) -> []u8 {
	if encoding_cache_directory == "" {
		return nil
	}
	heap := rt.heap_allocator()
	path := encoding_cache_path(coding, digest, level)
	defer delete(path, heap)
	packed, read_err := os.read_entire_file(path, heap)
	if read_err != nil {
		return nil
	}
	if len(packed) == 0 || len(packed) >= len(body) || len(packed) > core.GZIP_MAX_OUTPUT {
		delete(packed, heap)
		return nil
	}
	decoded: [dynamic]u8
	decoded.allocator = heap
	defer delete(decoded)
	ok: bool
	switch coding {
	case .Brotli:
		ok = compress.brotli_decompress(&decoded, packed, expected_output_size = len(body)) == nil
	case .Gzip:
		ok = deflate.decompress_gzip(&decoded, packed, options = {max_output_size = len(body)}) == nil
	case .Identity:
	}
	if !ok || string(decoded[:]) != string(body) {
		delete(packed, heap)
		return nil
	}
	// A read keeps the entry young.
	now := time.now()
	_ = os.change_times(path, now, now)
	return packed
}

// Writes an encoding for later starts: staged, then renamed into place, so a
// reader never sees part of one. Failure only means the next start encodes again.
@(private)
store_encoding :: proc(coding: core.Content_Coding, digest: string, level: compress.Brotli_Level, packed: []u8) {
	if encoding_cache_directory == "" || packed == nil {
		return
	}
	heap := rt.heap_allocator()
	final := encoding_cache_path(coding, digest, level)
	defer delete(final, heap)
	nonce: [8]u8
	crypto.rand_bytes(nonce[:])
	temp := fmt.aprintf("%s.%16x%s", final, transmute(u64)nonce, ENCODING_CACHE_STAGING, allocator = heap)
	defer delete(temp, heap)
	if os.write_entire_file(temp, packed) != nil {
		_ = os.remove(temp)
		return
	}
	if os.rename(temp, final) != nil {
		_ = os.remove(temp)
	}
}
