#!/usr/bin/env bash
#
# Minimal self-contained test helpers for tmux-persist.
# No external test framework, no tmux-test submodule, no expect.
#
# Each test file sources this, calls `setup`, makes assertions, then
# `teardown` and `finish` (whose exit status reflects pass/fail).

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

TESTS_PASSED=0
TESTS_FAILED=0

TEST_SOCKET="persist-test-$$"
TEST_PERSIST_DIR=""

# Looked up once, before a test puts a stand-in for tmux first in $PATH: a server
# started through a stand-in would hand its marker variable to every job.
TEST_TMUX="$(type -P tmux)"
if [[ "$TEST_TMUX" == */persist-test* ]] ||
	{ [ -n "$TEST_TMUX" ] && head -c 2000 "$TEST_TMUX" | LC_ALL=C \grep -q SI_ACTIVE; }; then
	echo "tmux is a stand-in: $TEST_TMUX" >&2
	exit 1
fi
TEST_SERVER=(-L "$TEST_SOCKET")
tmuxp() { "$TEST_TMUX" "${TEST_SERVER[@]}" "$@"; }

# Test folders. A path that went wrong must never reach "rm -r": with an empty variable,
# "$DIR"/* is the root of the disk. So the file ends at once if a folder can't be made,
# and a folder is removed only if it is certainly one that was made here.
TEST_TMP="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
[ -n "$TEST_TMP" ] && [ -d "$TEST_TMP" ] || { echo "no folder for temporary files" >&2; exit 1; }

# Call it as a plain statement: in "$(...)" it could not end the file.
new_test_folder() { # variable to set
	local made
	made="$(mktemp -d "$TEST_TMP/persist-test.XXXXXX")" && is_test_folder "$made" ||
		{ echo "could not make a test folder (got '$made')" >&2; exit 1; }
	printf -v "$1" '%s' "$made"
}
# A folder of this user that mktemp made for a test, or "persist" in one of restores. The
# path may lead through links, as $TMPDIR does on macOS, but the folder itself is none.
is_test_folder() { # path
	local parent="${1%/*}" name="${1##*/}"
	[[ "$1" == /* ]] && [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || return 1
	if [[ "$name" == persist ]]; then
		[[ "$parent" == */pw.* ]] && is_test_folder "$parent"
		return
	fi
	[[ "$name" =~ ^(persist-test|persist-work|pw)\.[a-zA-Z0-9]{6}$ ]] &&
		[ "$(cd "$parent/" && pwd -P)" = "$TEST_TMP" ]
}
remove_test_folder() { # path
	is_test_folder "$1" || { echo "not a test folder, so not removed: '$1'" >&2; exit 1; }
	rm -r "$1" < /dev/null
}

# Sets a file's mtime to N days in the past, portably across BSD (macOS) and
# GNU touch/date. GNU's `touch -d "N days ago"` relies on GNU date's flexible
# parser; BSD touch also has a -d flag, but it only accepts a strict ISO 8601
# timestamp, not relative English phrases, so that form silently errors on
# macOS. -t [[CC]YY]MMDDhhmm[.SS] is accepted identically by both, so compute
# the target with whichever `date` dialect is present and feed touch that.
touch_days_ago() { # days file
	local days="$1" file="$2" ts
	if date -v-1d >/dev/null 2>&1; then
		ts="$(date -v-"${days}"d +%Y%m%d%H%M.%S)"
	else
		ts="$(date -d "$days days ago" +%Y%m%d%H%M.%S)"
	fi
	# Fail loudly, not silently: a bad $ts here would otherwise make touch
	# either error quietly (caller ignores the exit code) or - worse - no-op
	# and leave the file's mtime unchanged, which is exactly the failure mode
	# this helper exists to fix (a file meant to look "old" silently doesn't).
	if [ -z "$ts" ]; then
		echo "touch_days_ago: failed to compute a timestamp for '$days days ago'" >&2
		return 1
	fi
	touch -t "$ts" "$file"
}

# `tmux kill-server` returns before the server process actually finishes
# reaping its children - measured directly (see the fix this test file is
# for): ~0ms for a 1-pane tree, ~3.4s for a 100-pane one. A test case with a
# large session tree (e.g. case4b's 50+ phantom sessions) followed
# immediately by the next case's setup() starting a fresh server on the
# SAME socket path can hit that exact race between test cases, producing
# "server exited unexpectedly"/"no server running" failures that have
# nothing to do with whatever that next case is actually testing. Waits for
# the OLD server's process to actually exit (not just for its socket to
# stop answering, which can happen before the process is fully gone) before
# returning, so setup()/teardown() themselves are never a source of test
# flakiness.
_kill_test_server_and_wait() {
	local pid socket_path
	# Ask the live server for its own canonical socket path rather than
	# constructing one - two dead ends confirmed directly: (1) tmux resolves
	# its socket directory from $TMUX_TMPDIR or /tmp, never $TMPDIR, so
	# environments where $TMPDIR happens to also be set (common on macOS)
	# make guessing the wrong base directory an easy mistake; (2) even with
	# the right base directory, macOS's /tmp is a symlink to /private/tmp
	# and `lsof -t` does not dereference it when matching a socket path
	# argument - it needs the literal canonical path. #{socket_path}
	# already gives us that path pre-resolved, sidestepping both problems.
	socket_path="$(tmux -L "$TEST_SOCKET" display-message -p '#{socket_path}' 2>/dev/null)"
	[ -n "$socket_path" ] && pid="$(lsof -t "$socket_path" 2>/dev/null | head -1)"
	tmux -L "$TEST_SOCKET" kill-server 2>/dev/null
	[ -n "$pid" ] || return 0
	local waited=0
	while kill -0 "$pid" 2>/dev/null; do
		sleep 0.05
		waited=$((waited + 1))
		[ "$waited" -ge 200 ] && break   # 10s cap, comfortably past the measured worst case
	done
}

setup() {
	new_test_folder TEST_PERSIST_DIR
	_kill_test_server_and_wait
	# Fresh server that does NOT load the user's tmux config.
	tmuxp -f /dev/null new-session -d -s _bootstrap
	tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"
}

teardown() {
	_kill_test_server_and_wait
	remove_test_folder "$TEST_PERSIST_DIR"
	TEST_PERSIST_DIR=""
	[ -n "${SABOTAGE_SCRIPT:-}" ] && rm -f "$SABOTAGE_SCRIPT"
}

# Run plugin scripts through tmux run-shell (so $TMUX is set) and wait a beat.
save()        { tmuxp run-shell "$PLUGIN_DIR/scripts/save.sh quiet $*"; sleep 0.6; }
restore()     { tmuxp run-shell "$PLUGIN_DIR/scripts/restore.sh $* quiet"; sleep 1.5; }
load_plugin() { tmuxp run-shell "$PLUGIN_DIR/persist.tmux"; sleep 0.6; }
prune() {
	tmuxp run-shell "bash -c 'CURRENT_DIR=\"$PLUGIN_DIR/scripts\"; \
		source \"$PLUGIN_DIR/scripts/variables.sh\"; \
		source \"$PLUGIN_DIR/scripts/helpers.sh\"; read_retention && prune_all_old_backups'"
	sleep 0.4
}

# Create a session with a unique marker line in its pane.
make_session() { # name marker
	tmuxp new-session -d -s "$1"
	tmuxp send-keys -t "$1" "echo $2" Enter
	sleep 0.3
}

pane_text() { tmuxp capture-pane -pt "$1" -S -200 2>/dev/null; }

# Live pane count for one session, across all its windows. Not
# `list-panes -t X -a`: despite the -t, tmux's -a flag lists every pane on the
# whole server and ignores -t entirely - session-scoping needs -s instead.
live_pane_count() {
	tmuxp list-panes -s -t "$1" 2>/dev/null | wc -l | tr -d ' '
}

# Like restore(), but redirects the restore script's own stderr into $1
# (truncated first) instead of letting it go wherever `tmux run-shell` sends a
# job's stderr (nowhere useful - only a job's stdout is forwarded to the
# invoking client). This is the only way to see the plain `echo ... >&2`
# failure lines the all-sessions retry logic is expected to write.
# `tmux run-shell` blocks until the shell-command finishes, so by the time
# this returns the whole (possibly-retried) restore is already done - the
# trailing sleep is only to let tmux's own state settle, same as restore().
restore_capture_stderr() { # errfile [args...]
	local errfile="$1"; shift
	: > "$errfile"
	tmuxp run-shell "$PLUGIN_DIR/scripts/restore.sh $* quiet 2>>'$errfile'"
	sleep 1.5
}

# Same as restore_capture_stderr, but backgrounded so the caller can poll
# (see poll_until) for the failure line to appear and time it, rather than
# only finding out after the whole (possibly long, budget-scaled) run
# finishes. Bounding the wait this way also means a runaway/never-gives-up
# implementation fails the test instead of hanging the suite.
restore_capture_stderr_bg() { # errfile [args...]
	local errfile="$1"; shift
	: > "$errfile"
	tmuxp run-shell "$PLUGIN_DIR/scripts/restore.sh $* quiet 2>>'$errfile'" &
}

# Arms $1 (a hook name, e.g. "pre-restore-all") to append one line to $2 each
# time it fires - a cheap way to assert a hook fired exactly N times.
set_counter_hook() { # hook_name counter_file
	tmuxp set -g "@persist-hook-$1" "echo 1 >> '$2'"
}

# Number of times a counter hook armed via set_counter_hook has fired so far.
hook_fire_count() { # counter_file
	if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi
}

# Arms tmux's own native after-new-window/after-split-window hooks (NOT
# tmux-persist's @persist-hook-* system, and deliberately NOT
# after-new-session - see below) to kill the most-recently-created live pane
# belonging to session $1 the instant restore_all_panes() creates one,
# manufacturing a reproducible pane-count mismatch without depending on real
# kill-server teardown timing. These fire synchronously as part of the same
# tmux command that creates the pane/window - confirmed directly, no race.
# Deliberately NOT using @persist-hook-pre-restore-pane-processes: that fires
# once per session (not once per pane, and not during retries - see
# restore_structure_properties() in restore.sh), so it can't manufacture a
# mismatch *during* the retry-safe creation step the fix actually retries.
#
# Deliberately NOT after-new-session either: that fires on a session's
# FIRST/only pane, and killing a session's only pane kills the whole
# session with it - confirmed directly, this cascades into restore.sh's own
# SUBSEQUENT commands (e.g. select-pane on a pane index that never got
# created, split-window against a session that no longer exists) failing
# with real, unrelated tmux errors ("can't find session", "can't find
# pane") that leak onto stderr and are easily mistaken for this fix's own
# failure-reporting output. Restricting to after-new-window/after-split-window
# guarantees the target session's first pane is never touched, so a kill
# only ever removes one of several panes - a clean, non-destructive
# mismatch, not a session-destroying one.
#
# The kill logic lives in a standalone script file, not an inline quoted
# string: a hook's VALUE goes through tmux's own command parser AND its
# format-expansion, and the kill logic needs its own nested quotes/braces
# (`[ -n "$p" ]`, `#{pane_id}`) - inlined, those collide with the hook
# string's own quoting and get prematurely format-expanded (confirmed
# directly: both broke silently, one as a parse error, one as a literal
# pane id spliced into the command text before the nested list-panes call
# ever saw it). A script file sidesteps both: its contents are never parsed
# or format-expanded by tmux at all, only executed by bash.
#   mode "once"   - kills a pane only the first time $1 actually has 2+ live
#                   panes, then never again (tracked via flag file $3) - used
#                   to make exactly one attempt fail before a clean retry.
#   mode "always" - kills a pane every time $1 has 2+ live panes - used to
#                   make every attempt fail (persistent-failure cases). For a
#                   session with only ever 1 saved pane, this mode never
#                   fires (nothing non-first to kill) - use a multi-pane
#                   session for persistent-failure test cases.
#   $3 unused in "always" mode.
# Other sessions restored in the same run are unaffected: these are global
# hooks (fire for every session's creation events), but the kill command
# itself targets session $1 by name, so it's a no-op for any other session.
SABOTAGE_SCRIPT="${TMPDIR:-/tmp}/persist-test-sabotage-$$.sh"
_write_sabotage_script() {
	cat > "$SABOTAGE_SCRIPT" <<'EOF'
#!/usr/bin/env bash
session="$1"; mode="$2"; flag="$3"
[ "$mode" = "once" ] && [ -f "$flag" ] && exit 0
count="$(tmux list-panes -t "$session" 2>/dev/null | wc -l | tr -d ' ')"
[ "${count:-0}" -ge 2 ] || exit 0
p="$(tmux list-panes -t "$session" -F '#{pane_id}' 2>/dev/null | tail -1)"
[ -n "$p" ] || exit 0
tmux kill-pane -t "$p" 2>/dev/null
if [ "$mode" = "once" ]; then touch "$flag"; fi
exit 0
EOF
	chmod +x "$SABOTAGE_SCRIPT"
}
set_sabotage_hook() { # session mode [flag_file]
	local session="$1" mode="$2" flag="$3"
	_write_sabotage_script
	local hook_cmd="run-shell \"'$SABOTAGE_SCRIPT' '$session' '$mode' '$flag'\""
	local h
	for h in after-new-window after-split-window; do
		tmuxp set-hook -g "$h" "$hook_cmd"
	done
}

# Clears all three native hooks set-hook installs, so a later test case in
# the same file doesn't inherit a still-armed sabotage from an earlier one.
clear_sabotage_hook() {
	local h
	for h in after-new-session after-new-window after-split-window; do
		tmuxp set-hook -gu "$h" 2>/dev/null
	done
}

# --- window/pane focus inspection (added for deferred-focus-restore tests) ---
#
# Server-side "active window"/"active pane" state exists independent of any
# attached client (tmux tracks exactly one active window per session and one
# active pane per window regardless of whether a client is looking at them),
# so these can be read headlessly, without needing a real attached client.
# Mirrors save.sh's own get_active_window_index/get_alternate_window_index.
active_window_index() { # session
	tmuxp list-windows -t "$1" -F "#{window_active} #{window_index}" 2>/dev/null |
		awk '$1 == 1 { print $2 }'
}

alternate_window_index() { # session
	tmuxp list-windows -t "$1" -F "#{window_flags} #{window_index}" 2>/dev/null |
		awk '$1 ~ /-/ { print $2 }'
}

active_pane_index() { # session:window
	tmuxp list-panes -t "$1" -F "#{pane_active} #{pane_index}" 2>/dev/null |
		awk '$1 == 1 { print $2 }'
}

# --- control-mode client helpers (added for deferred-focus-restore tests) ---
#
# `tmux -C attach-session` (control mode) is a real attached client with no
# real TTY needed - confirmed empirically: it fires tmux's native
# client-attached hook and shows up in `list-clients` exactly like a normal
# interactive attach. Left with stdin already at EOF, though, it exits
# (`%exit`) immediately after attaching, before anything can rely on it
# still being attached. Holding its stdin open against a FIFO that we also
# hold open on our side (`exec N<>fifo`, both ends) keeps it attached
# indefinitely, until we explicitly close our end and kill it.
CONTROL_CLIENT_RECORDS=()
_control_client_next_fd=20
# Out-parameter set by attach_control_client, since it must be called as a
# plain statement, NOT via "$(...)" - command substitution forks a subshell,
# and this function mutates globals (CONTROL_CLIENT_RECORDS,
# _control_client_next_fd) that a subshell's copy would silently discard on
# exit, leaving the real (parent-shell) bookkeeping stuck empty forever and
# every call colliding on the same fifo/fd (confirmed directly: that's
# exactly what happened before this was switched to an out-parameter).
CONTROL_CLIENT_PID=""

# Attaches a persistent control-mode client to session $1 and blocks until
# the server actually registers it. Sets $CONTROL_CLIENT_PID to the client
# process's pid (pass it to detach_control_client later). Call as a plain
# statement: `attach_control_client foo; local pid="$CONTROL_CLIENT_PID"` -
# NOT `pid="$(attach_control_client foo)"` (see CONTROL_CLIENT_PID above).
attach_control_client() { # session
	local session="$1"
	# mktemp -u for a guaranteed-unique path per call, rather than deriving
	# one from the record count - safe even if a call is ever made from a
	# subshell (where mutations to CONTROL_CLIENT_RECORDS itself are lost,
	# but two calls must still never collide on the same fifo path).
	local fifo out
	fifo="$(mktemp -u "$TEST_PERSIST_DIR/.ctrl-fifo.XXXXXX")"
	out="$(mktemp -u "$TEST_PERSIST_DIR/.ctrl-out.XXXXXX")"
	mkfifo "$fifo"
	local fd=$_control_client_next_fd
	_control_client_next_fd=$((_control_client_next_fd + 1))
	eval "exec ${fd}<>'$fifo'"
	eval "tmuxp -C attach-session -t '$session' <&${fd} >'$out' 2>&1 &"
	local pid=$!
	CONTROL_CLIENT_RECORDS+=("${pid}:${fd}:${fifo}")
	local target_count="${#CONTROL_CLIENT_RECORDS[@]}" i=0
	while [ "$i" -lt 25 ]; do
		[ "$(tmuxp list-clients 2>/dev/null | \grep -c 'control-mode')" -ge "$target_count" ] && break
		sleep 0.2
		i=$((i + 1))
	done
	CONTROL_CLIENT_PID="$pid"
}

# Detaches one control client previously returned by attach_control_client:
# closes our side of its stdin fifo (so the client sees EOF), kills the
# process if it hasn't already exited, and removes the fifo file.
detach_control_client() { # pid
	local target="$1" rec pid fd fifo
	local -a keep=()
	for rec in "${CONTROL_CLIENT_RECORDS[@]}"; do
		pid="${rec%%:*}"
		if [ "$pid" = "$target" ]; then
			fd="${rec#*:}"; fd="${fd%%:*}"
			fifo="${rec##*:}"
			eval "exec ${fd}>&-" 2>/dev/null
			# only if it is still a job of this shell, or the pid may be another's by now
			jobs -rp | \grep -qx "$pid" && kill "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			rm -f "$fifo"
		else
			keep+=("$rec")
		fi
	done
	CONTROL_CLIENT_RECORDS=("${keep[@]}")
}

# Detaches every control client still tracked from attach_control_client.
# teardown() itself only kills the tmux server - it knows nothing about
# these background client processes/fifos, so test files call this
# themselves first.
detach_all_control_clients() {
	local rec pid
	for rec in "${CONTROL_CLIENT_RECORDS[@]}"; do
		pid="${rec%%:*}"
		detach_control_client "$pid"
	done
}

# Polls condition command $2.. every 0.2s until it exits 0 or $1 seconds pass.
# Returns the condition's last exit status. Used instead of a fixed sleep when
# the wait time itself varies by design (e.g. a retry give-up whose length
# scales with fleet size).
poll_until() { # timeout_seconds condition...
	local timeout="$1"; shift
	local max_iters=$(( timeout * 5 ))
	local i=0
	while [ "$i" -lt "$max_iters" ]; do
		"$@" && return 0
		sleep 0.2
		i=$((i + 1))
	done
	"$@"
}

# assertions
_ok() { TESTS_PASSED=$((TESTS_PASSED + 1)); printf '  ok   - %s\n' "$1"; }
_ko() { TESTS_FAILED=$((TESTS_FAILED + 1)); printf '  FAIL - %s\n' "$1"; }

assert_contains()     { case "$1" in *"$2"*) _ok "$3";; *) _ko "$3 (missing: $2)";; esac; }
assert_not_contains() { case "$1" in *"$2"*) _ko "$3 (unexpected: $2)";; *) _ok "$3";; esac; }
assert_file()         { [ -e "$1" ] && _ok "$2" || _ko "$2 (no file: $1)"; }
assert_no_file()      { [ ! -e "$1" ] && _ok "$2" || _ko "$2 (exists: $1)"; }
assert_eq()           { [ "$1" = "$2" ] && _ok "$3" || _ko "$3 (got '$1', want '$2')"; }
assert_ne()            { [ "$1" != "$2" ] && _ok "$3" || _ko "$3 (both '$1' == '$2')"; }

# --- commands without $TMUX ---
#
# Without $TMUX, tmux talks to the default socket, which can be the developer's own
# server. without_tmux runs a command that way, but only after proving that every
# "tmux" it can find leads to the test server. When in doubt it ends the test file
# and deletes nothing. It sends no signals.
#
#   setup_without_tmux            starts the test server (instead of setup)
#   without_tmux <command...>     $WT_STATUS and the file $WT_OUTPUT have the result
#   teardown_without_tmux         instead of teardown
WT_DIR=""
WT_LIMIT=10   # seconds
WT_READER=/bin/cat

setup_without_tmux() {
	new_test_folder WT_DIR
	mkdir "$WT_DIR/bin" "$WT_DIR/t" "$WT_DIR/home" "$WT_DIR/tmp" "$WT_DIR/persist" || exit 1
	WT_HOME="$WT_DIR/home"
	WT_TMUX_TMPDIR="$WT_DIR/t"
	WT_SOCKET="$WT_DIR/s"
	WT_LOG="$WT_DIR/log"
	WT_PATH="$WT_DIR/bin:$PATH"
	WT_TOKEN="$$-$RANDOM$RANDOM$RANDOM"
	WT_CALLS=0
	: > "$WT_LOG"
	TEST_SERVER=(-S "$WT_SOCKET")
	TEST_PERSIST_DIR="$WT_DIR/persist"
	write_guard_stand_in "$WT_DIR/bin/tmux" "$TEST_TMUX" "$WT_SOCKET" "$WT_LOG"
	tmuxp -f /dev/null new-session -d -s _bootstrap
	tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"
	tmuxp set -g @persist-test-token "$WT_TOKEN"
}

# A stand-in for tmux that adds the test socket to every call. It logs one line per
# call: "call -u ...", "call -- ..." (without -u), "version", "refused ..." or
# "recursion ...".
write_guard_stand_in() { # file real-tmux socket log
	{
		printf '#!/bin/bash\n'
		printf 'real=%q\nsocket=%q\nlog=%q\n' "$2" "$3" "$4"
		cat <<'EOF'
say() { printf '%s %s\n' "$1" "$all" >> "$log"; }
printf -v all '%q ' "$@"
[ -z "$SI_ACTIVE" ] || { say recursion; exit 97; }
export SI_ACTIVE=1
refuse() { say refused; echo "stand-in for tmux: refused" >&2; exit 96; }
[ -n "$socket" ] && [ -S "$socket" ] || refuse
utf8=--
while [ $# -gt 0 ]; do
	case "$1" in
		-u) utf8=-u; shift ;;
		-V) say version; exec "$real" -V ;;
		-S) [ "$2" = "$socket" ] || refuse; shift 2 ;;
		-*) refuse ;;
		*) break ;;
	esac
done
say "call $utf8"
[ "$utf8" = -u ] && exec "$real" -u -S "$socket" "$@"
exec "$real" -S "$socket" "$@"
EOF
	} > "$1"
	chmod +x "$1"
}

_wt_stop() { # reason
	{
		echo "  FAIL - without_tmux stopped: $1"
		echo "  Kept: $WT_DIR"
		echo "  Before you delete it, check that no process from it still runs. Its"
		echo "  stand-in for tmux keeps such a process away from your own server."
	} >&2
	[ -d "$WT_DIR" ] && echo "$1" >> "$WT_DIR/failed"
	exit 1
}

_wt_in_main_shell() { [ "$(exec /bin/sh -c 'echo "$PPID"')" = "$$" ]; }

_wt_inside() { # folder
	local real
	[ -n "$1" ] && real="$(cd "$1" 2>/dev/null && pwd -P)" && [[ "$real/" == "$WT_DIR/"* ]]
}

without_tmux() {
	local found answer end waited=0
	[ -n "$WT_DIR" ] && [ -d "$WT_DIR" ] && [ ! -e "$WT_DIR/failed" ] || _wt_stop "no test folder, or an earlier call failed"
	_wt_in_main_shell || _wt_stop "called in a subshell"
	_wt_inside "$WT_TMUX_TMPDIR" || _wt_stop "TMUX_TMPDIR is not in the test folder"
	_wt_inside "$WT_HOME" || _wt_stop "HOME is not in the test folder"
	[ -n "$WT_SOCKET" ] && _wt_inside "$(dirname "$WT_SOCKET")" || _wt_stop "the socket is not in the test folder"
	[ -S "$WT_SOCKET" ] || _wt_stop "the socket is not a socket"
	found="$(PATH="$WT_PATH"; hash -r; type -P tmux)"
	[ "$found" = "$WT_DIR/bin/tmux" ] || _wt_stop "tmux is not the stand-in"
	[ -n "$WT_TOKEN" ] || _wt_stop "no token"
	answer="$("$found" -u -S "$WT_SOCKET" show-option -gqv @persist-test-token 2>/dev/null)"
	[ "$answer" = "$WT_TOKEN" ] || _wt_stop "the test server does not have the token"

	WT_CALLS=$((WT_CALLS + 1))
	WT_OUTPUT="$WT_DIR/output.$WT_CALLS"
	WT_STATUS=""
	end="$WT_DIR/end.$WT_CALLS"
	# Every process of the command inherits the pipe, so the reader ends after the
	# last one of them.
	{
		/usr/bin/env -i PATH="$WT_PATH" HOME="$WT_HOME" TMUX_TMPDIR="$WT_TMUX_TMPDIR" \
			TMPDIR="$WT_DIR/tmp" SHELL=/bin/sh TERM=xterm LC_ALL=C \
			"$@" 9>&1 > "$WT_OUTPUT" 2>&1 < /dev/null
		echo $? > "$WT_DIR/status.$WT_CALLS"
	} | { "$WT_READER" > /dev/null && : > "$end"; } &
	while [ ! -e "$end" ]; do
		[ "$waited" -lt $((WT_LIMIT * 20)) ] || _wt_stop "timeout: a process of the command still runs, or its end is unknown"
		sleep 0.05
		waited=$((waited + 1))
	done
	WT_STATUS="$(cat "$WT_DIR/status.$WT_CALLS" 2>/dev/null)"
	[ -n "$WT_STATUS" ] || _wt_stop "the command did not start"
	! \grep -q '^recursion' "$WT_LOG" || _wt_stop "a stand-in called a stand-in"
}

_wt_server_gone() { ! tmuxp list-sessions >/dev/null 2>&1; }

teardown_without_tmux() {
	local call
	[ -d "$WT_DIR" ] && [ ! -e "$WT_DIR/failed" ] || _wt_stop "no test folder, or an earlier call failed"
	for ((call = 1; call <= WT_CALLS; call++)); do
		[ -e "$WT_DIR/end.$call" ] || _wt_stop "call $call has not ended"
	done
	tmuxp kill-server
	poll_until 10 _wt_server_gone || _wt_stop "the test server still answers"
	remove_test_folder "$WT_DIR"
	WT_DIR=""
	TEST_PERSIST_DIR=""
	TEST_SERVER=(-L "$TEST_SOCKET")
}

finish() {
	[ -z "$WT_DIR" ] || [ ! -e "$WT_DIR/failed" ] || _wt_stop "an earlier call failed"
	echo "  -> ${TESTS_PASSED} passed, ${TESTS_FAILED} failed"
	[ "$TESTS_FAILED" -eq 0 ]
}
