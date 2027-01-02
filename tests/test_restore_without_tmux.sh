#!/usr/bin/env bash
# Restores without $TMUX and without a UTF-8 locale, as a scheduled job runs them. tmux
# then prints "_" for every letter like "é", unless it is called with -u.

source "$(dirname "$0")/helpers/test_helpers.sh"

# Nothing below may run if a command without $TMUX could reach another server.
"$BASH" "$(dirname "$0")/helpers/check_without_tmux.sh" || exit 1

source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

make_test_folder pw
WORK="$made_folder"
DIR="$WORK/persist"
mkdir "$WORK/bin" "$WORK/panes" "$WORK/dé" "$DIR" || stop_file "cannot make folders in $WORK"
write_prog "$WORK/bin"
export PATH="$WORK/bin:$PATH"
setup_without_tmux
TEST_PERSIST_DIR="$DIR"
check_folders
TEST_SERVER=(-u "${TEST_SERVER[@]}")
tmuxp set -g @persist-dir "$DIR"
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-processes prog
tmuxp set -g automatic-rename off
tmuxp set -g default-shell /bin/bash
tmuxp set -g default-command "$SHELL_COMMAND"

cafe_snapshot() {
	empty_persist_dir
	: > "$WORK/starts"
	: > "$WORK/reads"
	begin_snapshot café
	add_window 0 wé 1 '*'
	pane_directory="$WORK/dé" add_pane 0 0 "prog saved_cafe" "OWN é" 1
	end_snapshot
}
close_cafe() {
	local id="$(id_of café)"
	[ -z "$id" ] || tmuxp kill-session -t "$id:"   # without an id it would be another session
}
assert_restored() { # label
	local pane
	assert_only_sessions "$1" café caf_
	assert_started_once "$1" saved_cafe
	pane="$(live_panes café)"
	assert_eq "$(listing café)" "0.0 wé 11|" "$1: window and pane as saved"
	assert_eq "$(basename "$(pane_value "$pane" '#{pane_current_path}')")" "dé" "$1: the folder of the pane"
	assert_eq "$(screen "$pane" | grep -cx 'OWN é')" 1 "$1: the text of the pane"
	assert_survives caf_ "$1: the session caf_ is unchanged"
}
# Without -u a letter can still come out right by luck, so the calls are checked too.
# Exempt are the spinner's messages and tmux -V.
assert_all_calls_utf8() { # label
	assert_eq "$(grep '^refused' "$WT_LOG")" "" "$1: no call of tmux was refused"
	[ "$(grep -c '^call' "$WT_LOG")" -gt 1 ] && _ok "$1: calls of tmux were logged" || _ko "$1: calls of tmux were logged"
	assert_eq "$(grep '^call --' "$WT_LOG" | grep -vE "^call -- display-message (.*ing\.\.\.|'' \$)" | cut -d ' ' -f 3 | sort | uniq -c | tr -s ' \n' ' ')" \
		"" "$1: every call of tmux has -u"
}

tmuxp new-session -d -s caf_ -x 80 -y 24
pane="$(live_panes caf_)"
wait_prompt "$pane"
note_pane caf_ "$pane"

for request in all café; do
	label="without TMUX, $request"
	cafe_snapshot
	: > "$WT_LOG"
	without_tmux "$RESTORE" quiet "$request"
	assert_restored "$label"
	assert_all_calls_utf8 "$label"
	close_cafe
done

# The session of the client. Its own pane may be kept or replaced: that is not checked here.
label="without TMUX, no name given"
tmuxp new-session -d -s café -x 80 -y 24
pane="$(live_panes café)"
wait_prompt "$pane"
empty_persist_dir
: > "$WORK/starts"
begin_snapshot café
add_window 0 wé 1 '*'
add_window 1 more
add_pane 0 0 "" "" 1
add_pane 1 0 "prog saved_cafe" "" 1
end_snapshot
attach_control_client "$(id_of café):"
: > "$WT_LOG"
without_tmux "$RESTORE" quiet
assert_only_sessions "$label" café caf_
assert_started_once "$label" saved_cafe
assert_contains "$(listing café)" "1.0 more" "$label: the missing window is created"
assert_survives caf_ "$label: the session caf_ is unchanged"
assert_all_calls_utf8 "$label"
detach_all_control_clients
close_cafe

cafe_snapshot
tmuxp run-shell "LC_ALL=C '$RESTORE' quiet café"
assert_restored "with TMUX, in the C locale"

teardown_without_tmux
TEST_PERSIST_DIR="$DIR"
check_folders
rm -r "$WORK"
finish
