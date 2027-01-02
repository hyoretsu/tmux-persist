#!/usr/bin/env bash
# Single safety steps of a restore that no other test misses: what it checks once more
# before each change, and what it leaves alone.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

active_places() { list_panes_of "$1" '#{window_index}.#{pane_index} #{window_active}#{pane_active}' | tr '\n' '|'; } # session

# Another restore takes the session over, as after a crash.
taken_over_later() {
	local point label state before
	for point in "the old pane is removed" "the second program is typed" "the focus is set"; do
		label="taken over before $point"
		begin_snapshot taken
		add_window 0 first
		add_window 1 second 1 '*'
		add_pane 0 0 "prog taken_0" "" 1
		case "$point" in
			"the old pane"*)
				new_idle taken
				note_pane old "$pane"
				si_hold point taken after 'tmux *split-window*' ;;
			"the second"*)
				add_pane 1 0 "prog taken_1" "" 1
				hold_typing point taken 1 ;;
			"the focus"*)
				add_pane 1 0
				add_pane 1 1 "" "" 1
				si_hold point taken after "$TYPING" ;;
		esac
		end_snapshot
		start_restore_run taken quiet taken
		if held_at point; then
			state="restoring-$$-$(date +%s)"
			set_state taken "$state"
			before="$(active_places taken)"
			si_go point
		fi
		finish_run taken
		assert_eq "$(state_of taken)" "$state" "$label: the state is left alone"
		case "$point" in
			"the old pane"*) assert_survives old "$label: it stays" ;;
			"the second"*)
				assert_started_once "$label" taken_0
				assert_started taken_1 0 "$label: it is not started" ;;
			"the focus"*) assert_eq "$(active_places taken)" "$before" "$label: it stays where it was" ;;
		esac
		assert_says taken "taken" "$label: the session is reported"
		end_case "$label"
	done
}

# After the last look at the processes. tmux shows a script under the name of its shell,
# so not "prog".
used_at_removal() {
	local label="a program is started in the old pane right before its removal"
	new_idle used
	lone_snapshot used
	si_hold removal used before 'tmux *kill-[pw]*'
	start_restore_run used quiet used
	if held_at removal; then
		run_cat "$pane"
		note_pane used "$pane" "$job"
		si_go removal
	fi
	finish_run used
	assert_survives used "$label: the pane is kept"
	end_case "$label"
}

# Its own hook may type when only a background program is possible. Any other may not.
unknown_foreground() {
	local label="the program in the foreground can't be read"
	two_window_snapshot used
	si_fail used 'ps *tpgid*' fail
	si_hold window used before 'tmux *new-window*'
	start_restore_run used quiet used
	if held_at window; then
		pane="$(live_panes used)"
		wait_prompt "$pane"
		run_program "$pane" live
		note_pane used "$pane" "$job"
		si_go window
	fi
	finish_run used
	assert_started_once "$label" used_1
	assert_eq "$(lines_read_by live)" 0 "$label: nothing is typed into the pane"
	assert_survives used "$label: the pane is unchanged"
	assert_says used "prog used_0" "$label: the program is reported"
	end_case "$label"
}

copy_mode_of() { pane_value "$1" '#{pane_in_mode} #{scroll_position} #{copy_cursor_x},#{copy_cursor_y}'; } # pane
pane_in_copy_mode() {
	local label how before
	for how in "before the check" "right before the call" "and stays there"; do
		label="a restored pane is put into copy mode, $how"
		two_window_snapshot used
		si_hold window used before 'tmux *new-window*'
		[ "$how" = "before the check" ] || hold_typing typing used 1
		start_restore_run used quiet used
		if held_at window; then
			pane="$(live_panes used)"
			wait_prompt "$pane"
			[ "$how" != "before the check" ] || tmuxp copy-mode -t "$pane"
			si_go window
			[ "$how" = "before the check" ] || { held_at typing && tmuxp copy-mode -t "$pane"; }
			before="$(copy_mode_of "$pane")"
			assert_eq "${before%% *}" 1 "setup: copy mode"
			[ "$how" = "before the check" ] || si_go typing
			# The first pane has had its turn by then.
			wait_started used_1
			poll_until 1 runs used_0
			assert_started used_0 0 "$label: nothing is typed meanwhile"
			assert_eq "$(copy_mode_of "$pane")" "$before" "$label: no key reaches copy mode"
			[ "$how" = "and stays there" ] || tmuxp send-keys -t "$pane" -X cancel
		fi
		finish_run used
		if [ "$how" = "and stays there" ]; then
			assert_started_once "$label" used_1
			assert_started used_0 0 "$label: the program is not started"
			assert_eq "$(copy_mode_of "$pane")" "$before" "$label: copy mode is as it was"
			assert_says used "prog used_0" "$label: the program is reported"
		else
			assert_started_once "$label" used_0 used_1
			assert_eq "$(run_errors used)" "" "$label: nothing is reported"
		fi
		end_case "$label"
	done
}

hooks_that_exit() {
	local label="hooks that run exit" hook
	two_window_snapshot one
	two_window_snapshot two
	for hook in pre-restore-all pre-restore-pane-processes post-restore-all; do
		tmuxp set -g "@persist-hook-$hook" "echo $hook >> '$WORK/hook-calls'; exit 3"
	done
	restore_run all quiet all
	assert_started_once "$label" one_0 one_1 two_0 two_1
	assert_contains "$(state_of one) $(state_of two)" "done-" "$label: the states are done"
	assert_eq "$(state_of one)$(state_of two)" "$(echo "$(state_of one)$(state_of two)" | sed 's/restoring[^ ]*//g')" "$label: no state stays restoring"
	assert_eq "$(sort "$WORK/hook-calls" | uniq -c | tr -s ' \n' ' ')" " 2 post-restore-all 2 pre-restore-all 2 pre-restore-pane-processes " "$label: each runs for each session"
	assert_eq "$(ls -A "$DIR" | grep -F .restore.)" "" "$label: no work folder is left"
	assert_eq "$RUN_STATUS" 0 "$label: exit code"
	for hook in pre-restore-all pre-restore-pane-processes post-restore-all; do tmuxp set -g "@persist-hook-$hook" ""; done
	rm -f "$WORK/hook-calls"
	end_case "$label"
}

# The saved active pane is the missing one.
window_of_the_user() {
	local label room before
	for room in "too small for another pane" "with room"; do
		label="a window that was there before, $room"
		new_idle mine
		tmuxp split-window -d -t mine:0
		tmuxp new-window -t mine:1
		[ "$room" = "with room" ] || tmuxp resize-pane -t mine:0.1 -y 1
		begin_snapshot mine
		add_window 0 saved 1 '*'
		add_pane 0 0
		add_pane 0 1
		add_pane 0 2 "" "" 1
		end_snapshot
		before="$(tmuxp list-windows -t mine: -F '#{window_id} #{window_layout}')"
		restore_run mine quiet mine
		if [ "$room" = "with room" ]; then
			assert_eq "$(active_places mine)" "0.0 01|0.1 00|0.2 00|1.0 11|" "$label: the same pane and window are active"
		else
			assert_eq "$(tmuxp list-windows -t mine: -F '#{window_id} #{window_layout}')" "$before" "$label: the same layout"
			assert_says mine "missing" "$label: the missing pane is reported"
		fi
		end_case "$label"
	done
}

# Else the program would seem to run, and nothing would name it.
slow_shell_after_interruption() {
	local label="the shell is still starting when an interrupted restore is completed"
	tmuxp set -g default-command "sleep 2; exec $SHELL_COMMAND"
	lone_snapshot slow
	si_hold created first after 'tmux *new-session*'
	start_restore_run first quiet slow
	if held_at created; then
		kill_run first
		si_go created
		finish_children first
		restore_run second quiet slow
		assert_says second "prog saved_slow" "$label: the program is reported"
		assert_eq "$(state_of slow)" unfinished "$label: the state is unfinished"
	fi
	end_case "$label"
}

# --- a hook of the user that swaps what a restore creates ---
mark_of() { tmuxp show-options -pqv -t "$1" @persist-pane; } # pane
swapped_by_hook() {
	local label how old id new
	for how in new-window split-window; do
		label="a hook swaps right after $how"
		new_idle swap
		old="$pane $(tmuxp split-window -d -h -P -F '#{pane_id}' -t "$pane")"
		begin_snapshot swap
		add_window 0 saved 1 '*'
		add_pane 0 0 "" "" 1
		add_pane 0 1
		if [ "$how" = new-window ]; then
			add_window 1 more
			add_pane 1 0 "" "" 1
			tmuxp set-hook -g after-new-window 'swap-window -d -s swap:0 -t swap:1'
		else
			add_pane 0 2
			tmuxp set-hook -g after-split-window 'swap-pane -d -s swap:0.0 -t swap:0.2'
		fi
		end_snapshot
		restore_run swap quiet swap
		tmuxp set-hook -gu "after-$how"
		new="$(live_panes swap | grep -vx -e "${old% *}" -e "${old#* }")"
		assert_eq "$(echo "$new" | grep -c '^%')" 1 "setup: one new pane"
		assert_eq "$(pane_value "$new" '#{window_index}.#{pane_index}')" 0.0 "setup: the hook has swapped"
		assert_eq "$(mark_of "$new")" restored "$label: the new pane is marked"
		for id in $old; do assert_eq "$(mark_of "$id")" "" "$label: a pane from before is not"; done
		end_case "$label"
	done
}

# Such a line can look like an answer to the restore's own call.
printed_by_hook() {
	local label hooks hook marked print
	# The last ones run in the calls that set the state, type a command and remove the old pane.
	for hooks in after-new-window after-split-window session-created \
		"after-set-option after-load-buffer after-paste-buffer after-kill-pane"; do
		label="a hook that prints, $hooks"
		lone_snapshot marked
		restore_run marked quiet marked
		wait_started saved_marked
		marked="$(live_panes marked)"
		assert_eq "$(mark_of "$marked")" restored "setup: a pane that a restore marked"
		two_window_snapshot printed
		if [ "$hooks" != session-created ]; then
			new_idle printed
			note_pane old "$pane"
		fi
		print="display-message -p -t $marked '#{pane_id}'"
		for hook in $hooks; do tmuxp set-hook -g "$hook" "$print ; display-message -p 'a line' ; $print"; done
		restore_run printed quiet printed
		for hook in $hooks; do tmuxp set-hook -gu "$hook"; done
		assert_eq "$(mark_of "$marked")" restored "$label: the earlier mark stays"
		[ "$hooks" = session-created ] || assert_removed old "$label: the old pane is replaced"
		assert_eq "$(listing printed)" "0.0 first 11|1.0 second 01|" "$label: windows and panes as saved"
		assert_eq "$(for pane in $(live_panes printed); do mark_of "$pane"; done | tr '\n' ' ')" "restored restored " "$label: the new panes are marked"
		assert_started_once "$label" printed_0 printed_1
		assert_contains "$(state_of printed)" "done-" "$label: the state is done"
		assert_eq "$(run_errors printed)" "" "$label: nothing is reported"
		end_case "$label"
	done
}

restore_setup
assert_ps_works
run_cases taken_over_later used_at_removal unknown_foreground pane_in_copy_mode hooks_that_exit \
	window_of_the_user slow_shell_after_interruption swapped_by_hook printed_by_hook
restore_teardown
finish
