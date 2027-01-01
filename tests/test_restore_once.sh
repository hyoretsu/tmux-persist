#!/usr/bin/env bash
# Every pane, program and text comes back once, whatever else happens at the same time:
# the hook, a second restore, or a user who closes or renames the session.
#
# $ROUNDS: more rounds for the cases that depend on timing. Only then do two restores
# start together without a fixed order. Before merging: ROUNDS=12 ONLY=hook_and_restores,
# ROUNDS=20 ONLY=started_together.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

shows_text_once() { [ "$(screen "$1" | grep -c "^$2\$")" = 1 ]; } # pane text
assert_two_windows() { # session label
	local number pane
	assert_started_once "$2" "$1_0" "$1_1"
	assert_eq "$(listing "$1")" "0.0 first 11|1.0 second 01|" "$2: windows and panes as saved ($1)"
	for number in 0 1; do
		pane="$(tmuxp list-panes -t "$1:$number" -F '#{pane_id}' 2>/dev/null)"
		poll_until 5 shows_text_once "$pane" "OWN_$1_$number" && _ok "$2: the text of $1:$number" || _ko "$2: the text of $1:$number"
	done
}

# --- the hook, "all", and restores by name ---
hook_and_restores() {
	local round session
	load_with_hook
	for ((round = 1; round <= ${ROUNDS:-2}; round++)); do
		for session in once1 once2 once3; do two_window_snapshot "$session"; done
		restore_run all quiet all
		for session in once1 once2 once3; do restore_run "$session" quiet "$session"; done
		wait_hooks 3
		for session in once1 once2 once3; do assert_two_windows "$session" "with the hook, round $round"; done
		assert_eq "$(session_names)" "_bootstrap once1 once2 once3 " "with the hook, round $round: no other session"
		end_case "with the hook, round $round"
	done
	unload_hook
}

# --- the hook of a session that a restore creates ---
# It runs to its end before the restore goes on, and once more afterwards.
late_hook() {
	local label="a late hook" panes state
	load_with_hook
	three_pane_snapshot late saved
	set_counter_hook pre-restore-all "$WORK/restores"
	si_hold created late after 'tmux *new-session*'
	start_restore_run late quiet late
	if held_at created; then
		wait_hooks 1
		si_go created
	fi
	finish_run late
	assert_three_panes late saved "$label"
	assert_eq "$(hook_fire_count "$WORK/restores")" 1 "$label: restored once"
	panes="$(live_panes late)" state="$(state_of late)"
	assert_contains "$state" "done-" "$label: the state is done"
	restore_run hook _hook "_session_id=$(id_of late)" quiet
	assert_eq "$(live_panes late)" "$panes" "$label: the same panes after one more"
	assert_eq "$(state_of late)" "$state" "$label: the same state after one more"
	assert_eq "$(hook_fire_count "$WORK/restores")" 1 "$label: still restored once"
	assert_three_panes late saved "$label, after one more"
	tmuxp set -g @persist-hook-pre-restore-all ""
	end_case "$label"
	unload_hook
}

# --- two restores of one session ---
second_while_first_types() {
	local label="a second restore" first
	three_pane_snapshot two saved
	si_hold typing first before 'tmux *send-keys*prog saved_*'
	start_restore_run first quiet two
	first="$started"
	if held_at typing; then
		restore_run second quiet two
		_ended "$first" && _ko "$label: it ends while the first is held" || _ok "$label: it ends while the first is held"
		assert_says second "two" "$label: names the session"
		assert_says second "being restored" "$label: says why it does nothing"
		si_go typing
	fi
	finish_run first
	assert_three_panes two saved "$label"
	assert_done_since "$(created_at two)" two "$label"
	end_case "$label"
}

# The first has read that the state is unset, and then the second restores everything.
second_before_first_claims() {
	local label="a restore that lost the race" panes state
	new_idle race
	three_pane_snapshot race saved
	si_hold claim first before 'tmux *if-shell*@persist-session*'
	start_restore_run first quiet race
	if held_at claim; then
		restore_run second quiet race
		assert_three_panes race saved "$label, before it goes on"
		panes="$(live_panes race)" state="$(state_of race)"
		si_go claim
		finish_run first
		assert_eq "$(live_panes race)" "$panes" "$label: the same panes"
		assert_eq "$(state_of race)" "$state" "$label: the same state"
		assert_says first "being restored" "$label: says why it does nothing"
	fi
	finish_run first
	assert_three_panes race saved "$label"
	end_case "$label"
}

# The second restore creates the session right before the first would.
both_create() {
	local label="two restores create the same session"
	three_pane_snapshot two saved
	si_hold creating first before 'tmux *new-session*'
	start_restore_run first quiet two
	if held_at creating; then
		si_hold typing second before 'tmux *send-keys*prog saved_0_0*'
		start_restore_run second quiet two
		if held_at typing; then
			si_go creating
			finish_run first
			assert_says first "being restored" "$label: the first says why it does nothing"
			assert_eq "$(cat "$WORK/starts")" "" "$label: the first starts nothing"
			si_go typing
		fi
		si_go creating
	fi
	finish_run first
	finish_run second
	assert_three_panes two saved "$label"
	assert_only_sessions "$label" two
	assert_contains "$(state_of two)" "done-" "$label: the state is done"
	end_case "$label"
}

started_together() {
	local round label
	for ((round = 1; round <= ${ROUNDS:-0}; round++)); do
		label="two at the same time, round $round"
		three_pane_snapshot both saved
		start_restore_run first quiet both
		start_restore_run second quiet both
		finish_run first
		finish_run second
		assert_three_panes both saved "$label"
		end_case "$label"
	done
}

# A rerun takes over what a killed restore left. What is still alive of that one stops.
taken_over() {
	local label="the state belongs to another restore" state
	three_pane_snapshot taken saved
	si_hold pane first before 'tmux *split-window*'
	start_restore_run first quiet taken
	if held_at pane; then
		state="restoring-$$-$(date +%s)"
		set_state taken "$state"
		si_go pane
	fi
	finish_run first
	assert_eq "$(cat "$WORK/starts")" "" "$label: no program is started"
	assert_not_contains "$(listing taken)" "1.0" "$label: no other window is created"
	assert_eq "$(state_of taken)" "$state" "$label: the state is left alone"
	assert_says first "taken" "$label: the session is reported"
	end_case "$label"
}

# --- a session that the user closes or renames during its restore ---
# Calls <change> while the restore of "gone" is held at each of three points.
at_three_points() { # label change check
	local point pattern before
	for point in "the second pane" "the first program" "the second program"; do
		case "$point" in
			"the second pane") pattern='tmux *split-window*' ;;
			"the first program") pattern='tmux *send-keys*prog saved_0_0*' ;;
			"the second program") pattern='tmux *send-keys*prog saved_0_1*' ;;
		esac
		new_idle other
		run_program "$pane" live
		note_pane other "$pane" "$job"
		three_pane_snapshot gone saved
		si_hold point gone before "$pattern"
		start_restore_run gone quiet gone
		if held_at point; then
			gone_id="$(id_of gone)"
			"$2"
			si_go point
		fi
		finish_run gone
		"$3" "$1 before $point"
		assert_survives other "$1 before $point: another session is unchanged"
		end_case "$1 before $point"
	done
}
_close() { before="$(cat "$WORK/starts")"; tmuxp kill-session -t "$gone_id"; }
assert_closed() { # label
	assert_eq "$(session_names)" "_bootstrap other " "$1: it is not created again"
	assert_contains "$(run_errors gone | grep -i 'skipped\|closed')" "gone" "$1: it is reported as skipped"
	assert_eq "$(cat "$WORK/starts")" "$before" "$1: no program is started"
}
closed_during_restore() { at_three_points "closed" _close assert_closed; }

_rename() { started_at="$(date +%s)"; tmuxp rename-session -t "$gone_id" moved; }
assert_renamed() { # label
	assert_eq "$(session_names)" "_bootstrap moved other " "$1: only the new name exists"
	assert_eq "$(id_of moved)" "$gone_id" "$1: the same session"
	assert_three_panes moved saved "$1"
	assert_done_since "$started_at" moved "$1"
}
renamed_during_restore() { at_three_points "renamed" _rename assert_renamed; }

# --- the server ends during "all" ---
_server_gone() { _ended "$SERVER_PID"; }
server_ends() {
	local label="the server ends"
	lone_snapshot server1 server2 server3
	si_hold typing all before 'tmux *send-keys*prog saved_server*'
	start_restore_run all quiet all
	if held_at typing; then
		assert_eq "$(session_names | wc -w | tr -d ' ')" 2 "$label: one session is restored so far"
		tmuxp kill-server
		poll_until 10 _server_gone || _ko "setup: the server ends"
		si_go typing
	fi
	finish_run all
	assert_eq "$(tmuxp list-sessions -F '#{session_name}' 2>/dev/null)" "" "$label: no server is started again"
	start_again "$label"
}
# The next case needs a server.
_no_server() { ! tmuxp list-sessions >/dev/null 2>&1; }
start_again() { # label
	si_check "$1"
	si_reset
	si_ps terminal
	tmuxp kill-server 2>/dev/null
	poll_until 10 _no_server || _ko "setup: no server is left"
	start_server
	end_case "$1, afterwards"
}

# The server ends right before a restore creates a session. Only a server that the restore
# starts itself would read the settings in this home: the others get "-f /dev/null".
server_ends_before_creation() {
	local label="the server ends before a session is created" next
	printf 'run-shell "echo read >> %s"\n' "'$WORK/settings'" > "$HOME/.tmux.conf"
	for next in "" ", and another one is started"; do
		three_pane_snapshot late saved
		si_hold creating late before 'tmux *new-session*'
		start_restore_run late quiet late
		if held_at creating; then
			tmuxp kill-server
			poll_until 10 _server_gone || _ko "setup: the server ends"
			[ -z "$next" ] || start_server
			si_go creating
		fi
		finish_run late
		assert_eq "$(session_names)" "${next:+_bootstrap }" "$label$next: no session is left behind"
		assert_eq "$(cat "$WORK/starts")" "" "$label$next: no program is started"
		assert_eq "$(cat "$WORK/settings" 2>/dev/null)" "" "$label$next: the restore starts no server, which would read the user's settings"
		rm -f "$WORK/settings"
		start_again "$label$next"
	done
	rm "$HOME/.tmux.conf"
}

restore_setup
run_cases hook_and_restores late_hook second_while_first_types second_before_first_claims \
	both_create started_together taken_over closed_during_restore renamed_during_restore server_ends \
	server_ends_before_creation
restore_teardown
finish
