package saba_javascript_test

import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// The browser runtime's logic that needs no DOM (scheduler, reads, mutations,
// editor, window math, entries) is exercised by Node's own test runner. This
// suite runs it so `task test` covers it. Chromium cases live in tests/browser.
@(test)
runtime_modules_under_node :: proc(t: ^testing.T) {
	a := context.temp_allocator
	node := os.get_env("SABA_NODE", a)
	if node == "" {
		node = "node"
	}
	_, _, _, located := os.process_exec({command = {node, "--version"}}, a)
	if located != nil {
		if os.get_env("SABA_REQUIRE_NODE", a) != "" {
			testing.expectf(t, false, "Node is required (SABA_REQUIRE_NODE) but %s is not available: %v", node, located)
			return
		}
		log.warnf("Skipping the JavaScript runtime tests: %s is not available (%v). Set SABA_NODE.", node, located)
		return
	}
	directory := "tests/javascript"
	if !os.is_dir(directory) {
		directory = "."
	}
	state, output, errors, started := os.process_exec(
		{command = {node, "--test", "--test-reporter=spec"}, working_dir = directory},
		a,
	)
	if !testing.expectf(t, started == nil, "could not run node --test: %v", started) {
		return
	}
	passed := 0
	for line in strings.split_lines(string(output), a) {
		if !strings.contains(line, "pass ") {
			continue
		}
		trimmed := strings.trim_space(line)
		if at := strings.last_index_byte(trimmed, ' '); at >= 0 {
			if n, ok := strconv.parse_int(trimmed[at + 1:]); ok {
				passed = n
			}
		}
	}
	testing.expectf(t, passed > 0, "node --test ran no tests")
	testing.expectf(
		t,
		state.success && strings.contains(string(output), "fail 0"),
		"node --test failed (exit %d):\n%s\n%s",
		state.exit_code,
		string(output),
		string(errors),
	)
}
