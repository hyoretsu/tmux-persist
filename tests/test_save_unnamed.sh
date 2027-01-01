#!/usr/bin/env bash
# Unnamed (numeric-named) sessions are saved by default, like any other
# session - nothing is ever silently dropped out of the box. Skipping them
# (to avoid littering the persist dir with tmux's own throwaway auto-numbered
# sessions) is opt-in via @persist-save-unnamed 'off'.
#
# is_session_unnamed() can't just pattern-match the name (see helpers.sh): a
# session a user explicitly named with `-s <number>` is a real, intentional
# name that happens to look numeric, not tmux's own auto-assigned counter -
# both produce an identical string. Detection instead compares the name
# against the session's own #{session_id} (tmux's actual auto-naming
# formula), which only false-positives for a name that coincidentally equals
# that specific session's hidden internal counter value.

source "$(dirname "$0")/helpers/test_helpers.sh"
setup

# A session created without -s gets a numeric tmux name (0, 1, 2, ...).
unnamed="$(tmuxp new-session -dP -F '#{session_name}')"
assert_eq "$(printf '%s' "$unnamed" | grep -cE '^[0-9]+$')" "1" \
	"new-session without -s is numeric-named ($unnamed)"

# --- default: nothing is skipped, not even a genuinely auto-named session ---
save all
assert_file "$TEST_PERSIST_DIR/${unnamed}_"*.tgz "unnamed session saved by default"
assert_file "$TEST_PERSIST_DIR/${unnamed}_last" "unnamed session has a last pointer by default"

teardown

# =====================================================================
# Opt out (@persist-save-unnamed off): genuinely auto-named sessions are now
# skipped. What a manual save says about that is in test_save_message.sh.
# =====================================================================
setup
tmuxp set -g @persist-save-unnamed off

unnamed="$(tmuxp new-session -dP -F '#{session_name}')"
save all
assert_no_file "$TEST_PERSIST_DIR/${unnamed}_"*.tgz "unnamed session not saved when opted out"
assert_no_file "$TEST_PERSIST_DIR/${unnamed}_last" "no last pointer for unnamed session when opted out"

# --- named session alongside it is still saved ---
make_session proj PROJ_MARK
save all
assert_file "$TEST_PERSIST_DIR/proj_"*.tgz "named session saved even when opted out"

teardown

# =====================================================================
# A session explicitly named with -s, that happens to look numeric, is a
# real, deliberate name - not tmux's auto-naming counter. Even under
# opt-out mode, this must not be silently dropped. Regression test for the
# confirmed bug: before the #{session_id}-based fix, this session was
# indistinguishable from a genuinely unnamed one and got silently skipped.
# =====================================================================
setup
tmuxp set -g @persist-save-unnamed off

tmuxp new-session -d -s 42
tmuxp send-keys -t 42 "echo NAMED_42_MARK" Enter
sleep 0.3

save all
assert_file "$TEST_PERSIST_DIR/42_"*.tgz \
	"explicitly-named session '42' is saved despite looking numeric, even when opted out"
assert_file "$TEST_PERSIST_DIR/42_last" "'42' has a last pointer"

teardown

# =====================================================================
# As a target, a bare number can also mean a window or pane of the current
# session. With windows 1 and 2 in the current session, its id must not be taken
# for that of the sessions named "1" (unnamed) and "2" (named).
# =====================================================================
setup
tmuxp set -g @persist-save-unnamed off

unnamed="$(tmuxp new-session -dP -F '#{session_name}')"
tmuxp new-session -d -s work
tmuxp new-session -d -s 2
assert_eq "$(tmuxp list-sessions -F '#{session_id} #{session_name}' | grep -cxF -e '$1 1' -e '$2 work' -e '$3 2')" "3" \
	"sanity: 'work' has the id that '2' could be mistaken for"
tmuxp new-window -d -t work:1
tmuxp new-window -d -t work:2
attach_control_client work   # makes "work" the current session

save all
assert_file "$TEST_PERSIST_DIR/2_last" "session named '2' is saved next to a window 2"
assert_file "$TEST_PERSIST_DIR/work_last" "current session is saved"
assert_no_file "$TEST_PERSIST_DIR/${unnamed}_last" "unnamed session is skipped next to a window $unnamed"

detach_all_control_clients
teardown
finish
