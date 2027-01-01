#!/usr/bin/env bash
# A session name is data: whatever it contains, it must never be run as a
# command, split into several arguments or read as a restore.sh keyword.

source "$(dirname "$0")/helpers/test_helpers.sh"

# Whether a character is invisible, or valid at all, depends on the locale. Set
# before the server starts, so that the plugin's scripts inherit it.
for locale in en_US.UTF-8 C.UTF-8; do
	[ "$(LC_ALL=$locale locale charmap 2>/dev/null)" = "UTF-8" ] && export LC_ALL="$locale" && break
done

# Every payload calls "pwned <id>", found through $PATH and logging its argument.
# tmux rewrites or rejects ".", ":" or "$x" in session names, so a
# payload holding a marker path could fail to run for unrelated reasons.
new_test_folder BIN_DIR
PWNED_LOG="$BIN_DIR/log"
printf '#!/bin/sh\necho "$1" >> "%s"\n' "$PWNED_LOG" > "$BIN_DIR/pwned"
chmod +x "$BIN_DIR/pwned"
: > "$PWNED_LOG"
export PATH="$BIN_DIR:$PATH"

setup
# kill-session would otherwise start background saves that overlap the test's own.
tmuxp set -g @persist-save-on-exit off
load_plugin

RESTORED_LOG="$BIN_DIR/restored"
set_counter_hook post-restore-all "$RESTORED_LOG"

pwned()       { \grep -qx "$1" "$PWNED_LOG"; }
has_text()    { pane_text "$1" | \grep -q "$2"; }
restored_or_pwned() { [ "$(hook_fire_count "$RESTORED_LOG")" -gt "$1" ] || pwned "$2"; }
assert_not_pwned() { pwned "$1" && _ko "$2 (payload ran)" || _ok "$2"; }

# tmux kills a "#()" job when the client that started it exits, so hold the client.
run_format_job() { # id
	tmuxp display-message -p "#(pwned $1)" \; run-shell "sleep 0.5" >/dev/null
	poll_until 10 pwned "$1"
}

# Creates a session and prints its id. "#" is doubled because new-session
# expands formats in -s.
new_named() { tmuxp new-session -d -P -F '#{session_id}' -s "${1//\#/##}"; }
name_of()   { tmuxp list-windows -t "$1" -F '#{session_name}' | head -1; }
id_of() { # exact name
	tmuxp list-sessions -F '#{session_id} #{session_name}' |
		while read -r id name; do [ "$name" = "$1" ] && echo "$id"; done
}

# Waits until the session-created hooks queued so far have run: creates a saved
# session of its own and waits for it to be restored.
wait_for_hooks() {
	local count sentinel
	sentinel="$(new_named sentinel)"
	save sentinel
	tmuxp kill-session -t "$sentinel"
	count="$(hook_fire_count "$RESTORED_LOG")"
	sentinel="$(new_named sentinel)"
	poll_until 10 restored_or_pwned "$count" none
	tmuxp kill-session -t "$sentinel"
}

# Saves session <name> with <marker> on screen, then kills it.
save_and_kill() { # name marker
	local id="$(new_named "$1")"
	tmuxp send-keys -t "$id:" "echo $2" Enter
	poll_until 10 has_text "$id:" "^$2"
	save all
	tmuxp kill-session -t "$id"
}

# --- the payload command works in both places a name could be run from ---
tmuxp run-shell "true;pwned control-sh"
poll_until 10 pwned control-sh
pwned control-sh && _ok "control: payload runs from sh" || _ko "control: payload runs from sh"
run_format_job control-format
pwned control-format && _ok "control: payload runs from a format" || _ko "control: payload runs from a format"

# --- auto-restore on creation: the name is inert and its snapshot is restored ---
check_auto_restore() { # id name
	local id before
	save_and_kill "$2" "MARK_$1"
	before="$(hook_fire_count "$RESTORED_LOG")"
	id="$(new_named "$2")"
	poll_until 10 restored_or_pwned "$before" "$1"
	poll_until 5 has_text "$id:" "MARK_$1"
	assert_not_pwned "$1" "auto-restore, $1: name is not executed"
	assert_contains "$(pane_text "$id:")" "MARK_$1" "auto-restore, $1: session restored"
	tmuxp kill-session -t "$id"
}
check_auto_restore plain     'plain'
check_auto_restore space     'my project'
check_auto_restore semicolon 'a;pwned semicolon'
check_auto_restore dollar    'a$(pwned dollar)'
check_auto_restore backtick  'a`pwned backtick`'
check_auto_restore single    "a'b';pwned single;'c'"
check_auto_restore double    'a"b";pwned double;"c"'
check_auto_restore hash      'a;#(pwned hash)'
check_auto_restore quiet     'quiet'
# woman, zero-width joiner, laptop: macOS counts the joiner as a control character
check_auto_restore joiner    $'\360\237\221\251\342\200\215\360\237\222\273-dev'
# "plain" and the others are saved but not running: "all" must not bring them back
check_auto_restore all       'all'
assert_eq "$(id_of plain)" "" "a session named 'all' does not restore every session"

# --- the restore of sessions that already exist when the plugin loads ---
all_id="$(new_named all)"
poll_until 10 has_text "$all_id:" MARK_all
# As if the plugin had never been loaded, or this load would restore nothing anyway.
tmuxp set -gu @persist-initialized
tmuxp set -g @persist-marks ""
tmuxp set -t "$all_id:" @persist-session ""
load_plugin
assert_eq "$(id_of plain)" "" "loading with a session named 'all' does not restore every session"
tmuxp kill-session -t "$all_id"

# --- a session that is already gone is a silent no-op ---
before="$(hook_fire_count "$RESTORED_LOG")"
# With a client attached, the fallback for a missing session name would be to
# restore that client's session ("plain", which has a snapshot).
plain_id="$(new_named plain)"
poll_until 10 restored_or_pwned "$before" none
attach_control_client plain
before="$(hook_fire_count "$RESTORED_LOG")"
# Through a file: tmux 3.3 and 3.4 show run-shell output in a pane instead.
tmuxp run-shell "'$PLUGIN_DIR/scripts/restore.sh' '_session_id=\$9999' quiet >'$BIN_DIR/gone' 2>&1; echo status=\$? >>'$BIN_DIR/gone'"
assert_eq "$(cat "$BIN_DIR/gone")" "status=0" "session already gone: exits quietly"
assert_eq "$(tmuxp list-clients -F '#{client_session}')" "plain" "session already gone: a client is attached"
assert_eq "$(hook_fire_count "$RESTORED_LOG")" "$before" "session already gone: nothing restored"
detach_all_control_clients
tmuxp kill-session -t "$plain_id"

# --- a name that looks like an id must not be used as a target: "$<n>" is another
# live session, whose pane would be replaced ---
victim="$(new_named victim)"
panes="$(tmuxp list-panes -t "$victim:" -F '#{pane_id}')"
id="$(new_named "$victim")"
tmuxp rename-window -t "$id:" own-window
save all
assert_eq "$(tar xzOf "$TEST_PERSIST_DIR/$(name_of "$id")_last" ./layout 2>/dev/null | cut -f 1,4 | \grep '^window')" $'window\t:own-window' \
	"id-like name: saved with its own window, not the other session's"
# An older version saved the other session under it, which this link imitates.
ln -sf "$(readlink "$TEST_PERSIST_DIR/victim_last")" "$TEST_PERSIST_DIR/${victim}_last"
tmuxp kill-session -t "$(id_of "$victim")"
new_named "$victim" >/dev/null
wait_for_hooks
assert_ne "$(id_of "$victim")" "" "id-like name: session exists"
assert_file "$TEST_PERSIST_DIR/${victim}_last" "id-like name: snapshot exists"
assert_eq "$(tmuxp list-panes -t "$victim:" -F '#{pane_id}')" "$panes" "id-like name: the session with that id keeps its pane"
tmuxp kill-session -t "$(id_of "$victim")"
tmuxp kill-session -t "$victim"

# --- restoring recreates the session, so the name reaches tmux and the pane's shell ---
tmuxp set -g @persist-auto-restore off
load_plugin
check_recreate() { # id name
	local id name
	rm -f "${TEST_PERSIST_DIR:?}"/*
	id="$(new_named "$2")"; name="$(name_of "$id")"; tmuxp kill-session -t "$id"
	save_and_kill "$2" "MARK_$1"
	restore all
	id="$(id_of "$name")"
	poll_until 5 has_text "$id:" "MARK_$1"
	# "#()" jobs run in the background: once a later one is done, so is the payload
	run_format_job "after-$1"
	assert_not_pwned "$1" "recreate, $1: name is not executed"
	assert_ne "$id" "" "recreate, $1: session has its exact name"
	assert_contains "$(pane_text "$id:")" "MARK_$1" "recreate, $1: contents restored"
	[ -n "$id" ] && tmuxp kill-session -t "$id"
}
check_recreate quote-pane    "a';pwned quote-pane;'"
# Without run_format_job's trick a job only survives if tmux stays busy for a few
# milliseconds, which is what starting these extra jobs does.
PADDING="$(printf '#(a%d)' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20)"
check_recreate format-job    "a#(pwned format-job)$PADDING"

# without saved pane contents the session is created by a different command
tmuxp set -g @persist-capture-pane-contents off
rm -f "${TEST_PERSIST_DIR:?}"/*
id="$(new_named "a#(pwned no-contents)$PADDING")"
name="$(name_of "$id")"
save all
tmuxp kill-session -t "$id"
restore all
run_format_job after-no-contents
assert_not_pwned no-contents "recreate, no-contents: name is not executed"
assert_ne "$(id_of "$name")" "" "recreate, no-contents: session has its exact name"

# a grouped session is recreated separately, from its name alone
new_named original >/dev/null
check_grouped() { # id name
	local id name
	rm -f "${TEST_PERSIST_DIR:?}"/*
	id="$(tmuxp new-session -d -P -F '#{session_id}' -s "${2//\#/##}" -t original)"
	name="$(name_of "$id")"
	save all
	tmuxp kill-session -t "$id"
	restore all
	run_format_job "after-$1"
	assert_not_pwned "$1" "recreate, $1: name is not executed"
	assert_ne "$(id_of "$name")" "" "recreate, $1: grouped session has its exact name"
}
check_grouped grouped-job   "b#(pwned grouped-job)$PADDING"
# "#{" alone is enough to change the name, and where ":" is allowed to run a job
check_grouped grouped-value 'c#{session_id}'

teardown
remove_test_folder "$BIN_DIR"
finish
