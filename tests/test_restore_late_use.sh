#!/usr/bin/env bash
# More ways in which a pane comes into use during its own restore: through other
# sessions, while the restore waits for a helper, before the first pane is created, and
# when the hook does the restore.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"
source "$(dirname "$0")/helpers/late_use.sh"

window_linked()     { changes_during_restore linked "the window is linked during the restore" link_window; }
group_joined()      { changes_during_restore grouped "a group member is created during the restore" join_group; }

hook_window_opened()  { changes_during_restore hook_window "hook, a window is opened" open_window hook; }
hook_shell_replaced() { changes_during_restore hook_shell "hook, the shell is replaced" replace_shell hook; }
hook_window_linked()  { changes_during_restore hook_linked "hook, the window is linked" link_window hook; }
hook_job_started()    { changes_during_restore hook_job "hook, a job is started, and the session is 7 s old at the end" late_job hook; }

# The same before the first pane is created.
changes_before_creating() { # session label change
	local session="$1" label="$2"
	new_restorable "$session"
	job=""
	si_hold creating "$session" before "tmux *split-window*"
	start_restore_run "$session" quiet "$session"
	if held_at creating; then
		assert_old_pane_is_there "$label"
		"$3"
		note_pane "$session" "$old" "$job"
		si_go creating
	fi
	finish_run "$session"
	assert_survives "$session" "$label: the pane is kept"
	assert_young "$label" "$session"
	assert_programs_once "$session" "$label"
	end_case "$label"
}
program_started_first() { changes_before_creating first_program "a program is started before the first pane" start_program; }
window_opened_first()   { changes_before_creating first_window "a window is opened before the first pane" open_window; }

# A helper runs when the processes are read, and has ended when they are read again.
# The other conditions must not be judged by what was true before that wait.
window_opened_while_waiting() {
	local session=waiting label="a window is opened while the restore waits for a helper"
	[ -n "$creating_kind" ] || unchanged
	new_restorable waiting
	if hold_after_creating waiting; then
		assert_old_pane_is_there "$label"
		run_background_job "$old"
		if next_gate "$gate" first_look waiting before "ps *-t *" &&
			next_gate first_look second_look waiting before "ps *-t *"; then
			open_window
			type_line "$old" 'kill %1; wait'
			poll_until 10 _ended "$job"
			wait_prompt "$old"
			note_pane waiting "$old"
			si_go second_look
		fi
	fi
	finish_run waiting
	assert_old_pane_is_there "$label, afterwards"
	assert_young "$label" waiting
	assert_programs_once waiting "$label"
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases window_linked group_joined window_opened_while_waiting \
	program_started_first window_opened_first \
	hook_window_opened hook_shell_replaced hook_window_linked hook_job_started
restore_teardown
finish
