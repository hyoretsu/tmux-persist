#!/usr/bin/env bash
# Loading the plugin into a server with running work, or turning auto-restore on there:
# only new, unused sessions are restored, and every session ends with a state.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# "older" stays for all cases. The other sessions are at least 40 s younger: a load may
# wait several seconds for a pane in use, and they must still be new after that.
_is_40_s_old() { [ $(($(date +%s) - $(created_at older))) -ge 40 ]; }
new_used_and_older() {
	[ -n "$(id_of older)" ] || new_idle older
	KEPT_SESSION=older
	set_state older ""
	note_pane older "$(live_panes older)"
	poll_until 50 _is_40_s_old
	new_idle background
	run_background_job "$pane"
	note_pane background "$pane" "$job"
}
# Now "older" is over a minute old, and every other one is new.
let_older_age() {
	local gap=$(( $(created_at background) - $(created_at older) ))
	appear_aged older $((gap + 10 > 61 ? gap + 10 : 61))
}
# Restoring "older" would show: the snapshot has one window more.
snapshot_of_older() {
	begin_snapshot older
	add_window 0 saved 1 '*'
	add_window 1 more
	add_pane 0 0 "prog saved_older" "" 1
	add_pane 1 0 "prog saved_older_more" "" 1
	end_snapshot
}
assert_older_unchanged() { # label
	assert_eq "$(live_panes older)" "$(head -1 "$WORK/panes/older")" "$1: no pane is added (older)"
	assert_started saved_older_more 0 "$1: no other program is started (older)"
}

# A hook may ignore a program in the first 5 s of a session, a load may not.
used_from_the_start() {
	local label="a program in a session 2 s old"
	new_idle older
	KEPT_SESSION=older
	new_idle busy
	run_background_job "$pane"
	note_pane busy "$pane" "$job"
	lone_snapshot busy
	appear_aged busy 2
	tmuxp set -g @persist-auto-restore on
	load
	assert_survives busy "$label: the pane is kept"
	assert_started saved_busy 0 "$label: its saved program is not started"
	unload_hook
	end_case "$label"
}

first_load() {
	local label="first load" session
	new_used_and_older
	new_idle program unsaved young
	run_program "$(live_panes program)" live
	note_pane program "$(live_panes program)" "$job"
	note_pane unsaved "$(live_panes unsaved)"
	note_pane young "$(live_panes young)"
	lone_snapshot background program young
	snapshot_of_older
	let_older_age
	tmuxp set -g @persist-auto-restore on
	load
	assert_removed young "$label: the new unused pane is replaced"
	assert_started_once "$label" saved_young
	for session in older background program unsaved; do
		assert_survives "$session" "$label: the pane is kept ($session)"
		assert_started "saved_$session" 0 "$label: its program is not started ($session)"
	done
	assert_older_unchanged "$label"
	assert_all_have_states "$label"
	assert_eq "$(marks)" 1 "$label: the marks are set"
	assert_young "$label" young background program
	unload_hook
	end_case "$label"
}

turned_on_later() {
	local label="auto-restore is turned on later" session
	load off
	new_used_and_older
	lone_snapshot background
	snapshot_of_older
	let_older_age
	tmuxp set -g @persist-auto-restore on
	load
	for session in older background; do
		assert_survives "$session" "$label: the pane is kept ($session)"
		assert_started "saved_$session" 0 "$label: its program is not started ($session)"
		assert_eq "$(state_of "$session")" "done" "$label: the state is done ($session)"
	done
	assert_older_unchanged "$label"
	unload_hook
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases used_from_the_start first_load turned_on_later
restore_teardown
finish
