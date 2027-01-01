#!/usr/bin/env bash
# A pane whose working directory contains spaces must save and restore to the exact
# same path. dump_panes used to collapse consecutive spaces. (tmux-resurrect#548)

source "$(dirname "$0")/helpers/test_helpers.sh"
setup

space_dir="$TEST_PERSIST_DIR/El  Gato/my work"
mkdir -p "$space_dir"
# tmux reports the path without symlinks (macOS: /var) or doubled slashes (a
# TMPDIR that ends in "/").
space_dir="$(cd "$space_dir" && pwd -P)"

# A session whose pane starts in the spaced directory.
tmuxp new-session -d -s spaced -c "$space_dir"
tmuxp send-keys -t spaced "echo SPACE_MARK" Enter
sleep 0.3
save spaced

# The stored layout must hold the path verbatim - no injected backslash.
layout="$TEST_PERSIST_DIR/restore/layout"
rm -rf "$TEST_PERSIST_DIR/restore"; mkdir -p "$TEST_PERSIST_DIR/restore"
tar xzf "$TEST_PERSIST_DIR/spaced_last" -C "$TEST_PERSIST_DIR/restore" 2>/dev/null
assert_contains     "$(cat "$layout")" "El  Gato/my work" "path stored with its spaces"
assert_not_contains "$(cat "$layout")" '\ ' "path not backslash-escaped"
rm -rf "$TEST_PERSIST_DIR/restore"

# Round-trip: restore lands the pane back in the spaced directory.
tmuxp kill-session -t spaced
tmuxp new-session -d -s spaced
restore spaced
assert_eq "$(tmuxp display-message -p -t spaced '#{pane_current_path}')" "$space_dir" \
	"restored pane cwd is the spaced path"
assert_contains "$(pane_text spaced)" "SPACE_MARK" "restored pane content"

teardown
finish
