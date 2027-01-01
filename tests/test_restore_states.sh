#!/usr/bin/env bash
# What a restore and an automatic save do in each state of a session, and the
# state that a restore leaves.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- a young idle session with one saved program, in each state ---
# "alive", "killed" and "reused" are the state "restoring": its owner runs and is held,
# was killed while a child of it goes on, or its number now belongs to another program.
processes() { # pid command...; the only processes that ps -p knows, besides the shells
	tmuxp list-panes -a -F '#{pane_pid} bash' > "$WORK/processes"
	[ "$#" = 0 ] || echo "$*" >> "$WORK/processes"
	si_ps terminal "$WORK/processes"
}
new_state() { # session state
	new_idle "$1"
	note_pane "$1" "$pane"
	lone_snapshot "$1"
	case "$2" in
		unset) ;;
		alive|killed)
			processes
			si_hold "$1" "owner_$1" before 'tmux *split-window*'
			start_restore_run "owner_$1" quiet "$1"
			held_at "$1"
			processes "$started" "bash $RESTORE quiet $1"
			[ "$2" = alive ] || kill_run "owner_$1" ;;
		reused)
			processes $$ "sleep 600"
			set_state "$1" "restoring-$$-$(date +%s)" ;;
		done59) set_state "$1" "done-$(($(date +%s) - 59))" ;;
		done60) set_state "$1" "done-$(($(date +%s) - 60))" ;;
		*) set_state "$1" "$2" ;;
	esac
	state="$(state_of "$1")"
}
end_owner() { # session state
	case "$2" in alive) si_go "$1"; finish_run "owner_$1" ;; killed) si_go "$1"; finish_children "owner_$1" ;; esac
}
STATES="unset alive killed reused unfinished done59 done60 done"

assert_replaced() { # session started label
	assert_removed "$1" "$3: the old pane is gone"
	assert_started_once "$3" "saved_$1"
	assert_done_since "$2" "$1" "$3"
}
assert_unchanged() { # session label
	assert_survives "$1" "$2: the pane is kept"
	assert_eq "$(live_panes "$1" | wc -l | tr -d ' ')" 1 "$2: no new pane"
	assert_started "saved_$1" 0 "$2: nothing is started"
	assert_eq "$(state_of "$1")" "$state" "$2: the same state"
}

by_name() {
	local name label start
	for name in $STATES; do
		label="by name, $name"
		new_state "$name" "$name"
		start="$(date +%s)"
		restore_run name quiet "$name"
		case "$name" in
			alive)
				assert_unchanged alive "$label"
				assert_says name "alive" "$label: names the session"
				assert_says name "being restored" "$label: says why it does nothing" ;;
			killed|reused|unfinished)
				assert_survives "$name" "$label: the pane is kept"
				assert_started "saved_$name" 0 "$label: nothing is started"
				assert_says name "prog saved_$name" "$label: the program is reported"
				assert_eq "$(state_of "$name")" unfinished "$label: the state is unfinished" ;;
			*) assert_replaced "$name" "$start" "$label" ;;
		esac
		end_owner "$name" "$name"
		[ "$name" = alive ] || [ "$(starts_of "saved_$name")" -le 1 ] || _ko "$label: started twice"
		end_case "$label"
	done
}

by_hook() {
	local name label start
	for name in $STATES; do
		label="hook, $name"
		new_state "$name" "$name"
		start="$(date +%s)"
		restore_run hook _hook "_session_id=$(id_of "$name")" quiet
		if [ "$name" = unset ]; then assert_replaced "$name" "$start" "$label"; else assert_unchanged "$name" "$label"; fi
		end_owner "$name" "$name"
		end_case "$label"
	done
}

# --- an automatic save ---
last_before=""
saved_again() { [ "$(last_of "$1")" != "$last_before" ]; } # session
assert_saved()     { saved_again "$1" && _ok "$2: saved" || _ko "$2: saved"; }         # session label
assert_not_saved() { saved_again "$1" && _ko "$2: not saved" || _ok "$2: not saved"; } # session label
quiet_save() { # session [run]
	last_before="$(last_of "$1")"
	run "${2:-save}" "$SAVE" quiet "$1"
}
# The states that a real restore leaves. The clock stands still for those with a time.
automatic_save() {
	local label finished
	new_state unset unset
	quiet_save unset
	assert_saved unset "save, unset, no hook"
	end_case "save, unset, no hook"

	new_state unset unset
	tmuxp set-hook -g session-created "run-shell \"true restore.sh\""
	tmuxp set -g @persist-marks 1
	quiet_save unset
	assert_not_saved unset "save, unset, its hook is due"
	tmuxp set-hook -gu session-created
	tmuxp set -g @persist-marks ""
	end_case "save, unset, its hook is due"

	new_state alive alive
	quiet_save alive
	assert_not_saved alive "save, alive"
	assert_eq "$(run_errors save)$(run_messages save)" "" "save, alive: no message"
	assert_eq "$(state_of alive)" "$state" "save, alive: the same state"
	end_owner alive alive
	end_case "save, alive"

	for label in killed reused; do
		new_state "$label" "$label"
		quiet_save "$label"
		assert_not_saved "$label" "save, $label, no client"
		assert_says save "$label" "save, $label, no client: reported on stderr"
		assert_eq "$(state_of "$label")" "$state" "save, $label, no client: the same state"
		start_client "$label"
		quiet_save "$label" seen
		assert_not_saved "$label" "save, $label, client"
		assert_eq "$(run_messages seen | grep -c "$label")" 1 "save, $label, client: one message"
		assert_eq "$(state_of "$label")" unfinished "save, $label, client: the state is unfinished"
		quiet_save "$label" again
		assert_not_saved "$label" "save, $label, again"
		assert_eq "$(run_messages again)" "" "save, $label, again: no message"
		end_client
		end_owner "$label" "$label"
		end_case "save, $label"
	done

	new_state fresh unset
	restore_run fresh quiet fresh
	wait_started saved_fresh
	finished="$(state_of fresh)"
	finished="${finished#done-}"
	si_clock epoch "$((finished + 59))"
	quiet_save fresh
	assert_not_saved fresh "save, 59 s after a restore"
	si_clock epoch "$((finished + 60))"
	quiet_save fresh
	assert_saved fresh "save, 60 s after a restore"
	end_case "save after a restore"

	complete_session complete
	restore_run complete quiet complete
	quiet_save complete
	assert_saved complete "save after a restore that had nothing to do"
	end_case "save after a restore that had nothing to do"
}

# --- the state afterwards ---
# Everything that is saved is there, and its program runs.
complete_session() { # session
	new_idle "$1"
	lone_snapshot "$1"
	run_program "$pane" "saved_$1"
	note_pane "$1" "$pane" "$job"
}
state_afterwards() {
	local found label
	for found in done "done-$(($(date +%s) - 30))" unset unfinished; do
		label="nothing is missing, found $found"
		complete_session complete
		[ "$found" = unset ] || set_state complete "$found"
		restore_run complete quiet complete
		case "$found" in
			done*) assert_eq "$(state_of complete)" "$found" "$label: the same state" ;;
			*) assert_eq "$(state_of complete)" "done" "$label: the state is done" ;;
		esac
		assert_survives complete "$label: the pane is kept"
		assert_eq "$(starts_of saved_complete)$(lines_read_by saved_complete)" 10 "$label: nothing is started"
		end_case "$label"
	done

	label="hook, no snapshot"
	new_idle unsaved
	note_pane unsaved "$pane"
	restore_run hook _hook "_session_id=$(id_of unsaved)" quiet
	assert_eq "$(state_of unsaved)" "done" "$label: the state is done"
	assert_eq "$(run_errors hook)$(run_output hook)$(run_messages hook)" "" "$label: no output"
	assert_survives unsaved "$label: the pane is kept"
	end_case "$label"
}

saves_around_restores() {
	local label="all, twice" state last session
	lone_snapshot twice
	restore_run first quiet all
	wait_started saved_twice
	state="$(state_of twice)" last="$(last_of twice)"
	assert_contains "$state" "done-" "$label: the state is done since the first"
	restore_run second quiet all
	assert_eq "$(state_of twice)" "$state" "$label: the same state after the second"
	type_line twice:0 "a change"
	run save "$SAVE" quiet twice
	assert_eq "$(last_of twice)" "$last" "$label: not saved yet"
	end_case "$label"

	label="a new name, with the hook"
	load_with_hook
	new_idle newname
	wait_hooks 1
	run save "$SAVE" quiet newname
	last="$(last_of newname)"
	assert_ne "$last" "" "$label: the first save is stored"
	type_line newname:0 "echo a change"
	wait_prompt "$pane"
	next_second
	run save "$SAVE" quiet newname
	assert_ne "$(last_of newname)" "$last" "$label: the second save is stored"
	end_case "$label"
	unload_hook
}

restore_setup
assert_ps_works
run_cases by_name by_hook automatic_save state_afterwards saves_around_restores
restore_teardown
finish
