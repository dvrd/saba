package saba_auth

import rt "base:runtime"
import "core:mem"
import "core:testing"
import "shared:async/budget"

@(test)
caller_scope_requires_all_arena_backing_to_share_managed_scope :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, rt.heap_allocator(), rt.heap_allocator())
	backing := mem.tracking_allocator(&track)
	first, error := budget.create_root({bytes = 64 * 1024, streams = 1}, backing)
	assert(error == .None)
	second, child := budget.create_child(first, {bytes = 64 * 1024, streams = 1})
	assert(child == .None)
	one, e1 := budget.create(first, {metadata_allocator = backing})
	two, e2 := budget.create(second, {metadata_allocator = backing})
	assert(e1 == nil && e2 == nil)
	scope, recognized := covered_scope(budget.allocator(one))
	testing.expect(t, recognized && budget.same_scope(scope, first))
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(
		&arena,
		block_allocator = budget.allocator(one),
		array_allocator = budget.allocator(one),
		block_size = 1024,
		out_band_size = 512,
	)
	bytes, allocation := make([]u8, 16, mem.dynamic_arena_allocator(&arena))
	assert(allocation == nil && len(bytes) == 16)
	scope, recognized = covered_scope(mem.dynamic_arena_allocator(&arena))
	testing.expect(t, recognized && budget.same_scope(scope, first))
	mem.dynamic_arena_destroy(&arena)
	mem.dynamic_arena_init(
		&arena,
		block_allocator = budget.allocator(one),
		array_allocator = budget.allocator(two),
		block_size = 1024,
		out_band_size = 512,
	)
	_, recognized = covered_scope(mem.dynamic_arena_allocator(&arena))
	testing.expect(t, !recognized)
	mem.dynamic_arena_destroy(&arena)
	_, recognized = covered_scope(rt.heap_allocator())
	testing.expect(t, !recognized)
	budget.binding_release(&one)
	budget.binding_release(&two)
	budget.release_scope(&second)
	budget.release_scope(&first)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	mem.tracking_allocator_destroy(&track)
}

@(test)
configured_scope_cannot_be_bypassed_by_an_unrelated_caller_allocator :: proc(t: ^testing.T) {
	caller, e1 := budget.create_root({bytes = 65536, streams = 1})
	configured, e2 := budget.create_root({bytes = 65536, streams = 1})
	assert(e1 == .None && e2 == .None)
	binding, error := budget.create(caller)
	assert(error == nil)
	adapter := Exchange {
		config = {scope = configured},
	}

	status, bytes, called := exchange(
		&adapter,
		{method = "GET", url = "https://no-network.invalid"},
		budget.allocator(binding),
	)
	testing.expect(t, status == 0 && bytes == nil && !called)
	view, snapshot_error := budget.snapshot(caller)
	assert(snapshot_error == .None)
	testing.expect_value(t, view.used, budget.Usage{})
	budget.binding_release(&binding)
	budget.release_scope(&caller)
	budget.release_scope(&configured)
}
