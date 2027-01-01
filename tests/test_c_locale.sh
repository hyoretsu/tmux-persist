#!/usr/bin/env bash
# Saving and restoring without a UTF-8 locale and without $TMUX, as a scheduled job
# does. tmux then prints "_" for every letter like "é" and for every tab, unless it
# is called with -u.

source "$(dirname "$0")/helpers/test_helpers.sh"

# Nothing below may run if a command without $TMUX could reach another server.
"$BASH" "$(dirname "$0")/helpers/check_without_tmux.sh" || exit 1

source "$(dirname "$0")/helpers/session_fixture.sh"

setup_without_tmux
# The test's own calls must not depend on the locale it was started in.
TEST_SERVER=(-u "${TEST_SERVER[@]}")
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g message-limit 10000

mkdir "$WT_DIR/dé"
new_own café 01 -c "$WT_DIR/dé"
cafe="$id"
# again, with a text and a window name that are not ASCII
tmuxp new-window -d -k -t "$cafe:0" -n wé -c "$WT_DIR/dé" "$(show_and_wait 'OWN_01 é')"
tmuxp set-window-option -t "$cafe:0" automatic-rename off > /dev/null
poll_until 10 has_line "$cafe:" 'OWN_01 é'
poll_until 10 has_line "$cafe:" end
new_plain() { new_own caf_ 02; plain="$id"; wait_for_own "$plain" 02; }
new_plain

# The log of the stand-in for tmux. Without -u, a letter can still come out right by
# luck, so the calls themselves are checked. Exempt is what the spinner shows.
assert_all_calls_utf8() { # label
	assert_eq "$(\grep '^refused' "$WT_LOG")" "" "$1: no call of tmux was refused"
	# more than the one that without_tmux makes itself
	[ "$(\grep -c '^call' "$WT_LOG")" -gt 1 ] && _ok "$1: calls of tmux were logged" || _ko "$1: calls of tmux were logged"
	assert_eq "$(\grep '^call --' "$WT_LOG" | \grep -v '^call -- display-message .*Saving\.\.\.' |
		cut -d ' ' -f 3 | sort | uniq -c | tr -s ' \n' ' ')" "" "$1: every call of tmux has -u"
	: > "$WT_LOG"
}

without_tmux tmux list-sessions -F '#{session_name}'
assert_eq "$(\grep -cx 'caf_' "$WT_OUTPUT")" "2" "tmux without -u prints caf_ for café"
: > "$WT_LOG"

# --- names and ids ---
write_call_program
call() { # function [args...]
	rm -f "$RUN_DIR/result"
	without_tmux bash "$RUN_DIR/call.sh" "$@"
	result="$(cat "$RUN_DIR/result")"
}
call session_id_by_name café
assert_eq "$result" "$cafe|0" "id of café"
call session_id_by_name caf_
assert_eq "$result" "$plain|0" "id of caf_"
call session_name_by_id "$cafe"
assert_eq "$result" "café|0" "name of the id of café"
tmuxp kill-session -t "$plain:"
call session_id_by_name caf_
assert_eq "$result" "|1" "id of caf_ while only café is live"
new_plain
: > "$WT_LOG"

# --- save all ---
member="$(tmuxp new-session -d -P -F '#{session_id}' -s gé -t "$cafe")"
without_tmux "$PLUGIN_DIR/scripts/save.sh" quiet all
assert_only_saved "save all" café caf_ gé _bootstrap
assert_own_snapshot "save all, caf_" caf_ caf_ 02
unpack_last café
assert_eq "$(fields pane 2,3,6)" "café	0	0" "save all, café: its own pane"
assert_eq "$(fields window 2,3,4,8)" "café	0	:wé	off" "save all, café: its own window"
folder="$(fields pane 8)"
assert_eq "${folder##*/}" "dé" "save all, café: its folder"
assert_eq "$(ls "$SNAPSHOT/pane_contents" 2>/dev/null)" "pane-café:0.0" "save all, café: one file of contents"
assert_eq "$(markers)" "OWN_01 é " "save all, café: its own text"
unpack_last gé
assert_eq "$(cat "$SNAPSHOT/layout" 2>/dev/null)" "grouped_session	gé	café	:	:0" "save all, gé: its group"
assert_all_calls_utf8 "save all"
tmuxp kill-session -t "$member:"
tmuxp kill-session -t "$plain:"

# --- a name that only looks like a live one ---
empty_persist_dir
without_tmux "$PLUGIN_DIR/scripts/save.sh" quiet caf_
assert_eq "$(files)" "" "caf_ while only café is live: nothing is saved"
assert_all_calls_utf8 "caf_ while only café is live"

attach_control_client "$cafe:"
without_tmux "$PLUGIN_DIR/scripts/save.sh" caf_
assert_ne "$(messages 'no session named caf_')" "0" "caf_ while only café is live, not quiet: the message"
assert_eq "$(files)" "" "caf_ while only café is live, not quiet: nothing is saved"
assert_all_calls_utf8 "caf_ while only café is live, not quiet"
detach_clients

# --- the folder of the snapshots ---
new_plain
folders() { ( cd "$WT_DIR" && ls -d */ ) | LC_ALL=C sort | tr '\n' ' '; }
mkdir "$WT_DIR/pé"; expected="$(folders)"; rmdir "$WT_DIR/pé"
tmuxp set -g @persist-dir "$WT_DIR/pé"
without_tmux "$PLUGIN_DIR/scripts/save.sh" quiet caf_
assert_eq "$(folders)" "$expected" "persist dir pé: no other folder appears"
mkdir -p "$WT_DIR/pé"
TEST_PERSIST_DIR="$WT_DIR/pé"
assert_only_saved "persist dir pé" caf_
assert_own_snapshot "persist dir pé" caf_ caf_ 02
assert_all_calls_utf8 "persist dir pé"
TEST_PERSIST_DIR="$WT_DIR/persist"
tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"
tmuxp kill-session -t "$plain:"

# --- the argument of a restore ---
run_script save.sh quiet café
assert_file "$TEST_PERSIST_DIR/café_last" "restore café: has a snapshot"
tmuxp kill-session -t "$cafe:"
cafe="$(tmuxp new-session -d -P -F '#{session_id}' -s café cat)"
REPORT="$RUN_DIR/report"
tmuxp set -g @persist-hook-pre-restore-all \
	"printf '%s,%s,%s\\n' \"\$RESTORE_SESSION\" \"\$RESTORE_SESSION_ID\" \"\$RESTORE_ORIGIN\" >> '$REPORT'"
without_tmux "$PLUGIN_DIR/scripts/restore.sh" quiet café
assert_eq "$(cat "$REPORT" 2>/dev/null)" "café,$cafe," "restore café: the session and its id"
tmuxp kill-session -t "$cafe:"

# --- the program that runs in a pane, as "ps" prints it. In the C locale, ps on macOS
# prints "é" as "M-CM-)" ---
tmuxp set -g @persist-save-command-strategy ps
touch "$WT_DIR/é.txt"
program="tail -f $WT_DIR/é.txt"
prog="$(tmuxp new-session -d -P -F '#{session_id}' -s prog "exec sh -c '$program; :'")"
program_runs() { [ "$(tmuxp display-message -p -t "$prog:" '#{pane_current_command}')" = tail ]; }
poll_until 10 program_runs
tmuxp set -g @persist-hook-post-save-layout "printf '%s\\n' \"\$LC_ALL\" >> '$REPORT'; :"

mkdir "$RUN_DIR/ps"
{
	printf '#!/bin/bash\n[ -z "$SI_ACTIVE" ] || { echo recursion >> %q; exit 97; }\nexport SI_ACTIVE=1\n' "$RUN_DIR/ps.log"
	printf 'charmap="$(/usr/bin/locale charmap)"\necho "$charmap" >> %q\n' "$RUN_DIR/ps.log"
	printf 'command=%q\n' "$program"
	printf '[ "$charmap" = UTF-8 ] || command="${command//é/M-CM-)}"\n'
	printf 'echo "%s $command"\n' "$(tmuxp display-message -p -t "$prog:" '#{pane_pid}')"
} > "$RUN_DIR/ps/ps"
chmod +x "$RUN_DIR/ps/ps"

assert_program_saved() { # label
	unpack_last prog
	assert_eq "$(fields pane 11)" ":$program" "$1: the program is stored as it is"
	assert_eq "$(cat "$REPORT" 2>/dev/null)" "C" "$1: hooks keep the locale"
}
save_program() { # label folder-with-ps
	local guard_path="$WT_PATH"
	empty_persist_dir; rm -f "$REPORT"
	WT_PATH="$2${2:+:}$guard_path"
	without_tmux "$PLUGIN_DIR/scripts/save.sh" quiet prog
	WT_PATH="$guard_path"
	assert_program_saved "$1, without TMUX"
	empty_persist_dir; rm -f "$REPORT"
	printf -v RUN_SETUP 'export LC_ALL=C PATH=%q$PATH' "$2${2:+:}"
	run_script save.sh quiet prog
	RUN_SETUP=""
	assert_program_saved "$1, with TMUX"
}
save_program "stand-in for ps" "$RUN_DIR/ps"
assert_eq "$(sort -u "$RUN_DIR/ps.log" 2>/dev/null)" "UTF-8" "stand-in for ps: ran in a UTF-8 locale"
if [ -n "$CI" ] || ps -o pid= -p $$ > /dev/null 2>&1; then
	save_program "real ps" ""
else
	echo "  skip - the real ps can't be run here"
fi

teardown_without_tmux
remove_test_folder "$RUN_DIR"
finish
