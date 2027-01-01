#!/usr/bin/env bash
# A restore never kills a pane that is in use, and types nothing into it. Each pane
# here fails one condition for being replaced, and has a saved program in its place.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# Creates the sessions first, so that they have the same age, then puts each in use.
# The name says how. Notes the pane of each.
new_used() { # session...
	local session first="$1"
	for session in "$@"; do
		job=""
		case "$session" in
			own_shell)   tmuxp new-session -d -s "$session" -x 80 -y 24 "env PS1=RDY HISTFILE= /bin/bash --norc" ;;
			own_program) tmuxp new-session -d -s "$session" -x 80 -y 24 "prog live_own_program" ;;
			group)
				tmuxp new-session -d -s group_main -x 80 -y 24
				tmuxp new-session -d -s "$session" -t group_main ;;
			linked)
				tmuxp new-session -d -s linked_too -x 80 -y 24 "exec sleep 600"
				tmuxp new-session -d -s "$session" -x 80 -y 24
				tmuxp link-window -d -s "$session:0" -t linked_too:5 ;;
			*) tmuxp new-session -d -s "$session" -x 80 -y 24 ;;
		esac
	done
	for session in "$@"; do
		job=""
		pane="$(live_panes "$session" | head -1)"
		[ "$session" = own_program ] || wait_prompt "$pane"
		case "$session" in
			program)       run_program "$pane" live_program ;;
			background)    run_background_job "$pane" ;;
			redirected)    run_background_job "$pane" "</dev/null >/dev/null 2>&1" ;;
			stopped)       run_stopped_job "$pane" ;;
			own_program)   wait_started live_own_program; job="$(process_of live_own_program)" ;;
			replaced)
				type_line "$pane" "exec sleep 600"
				poll_until 10 _runs_sleep "$pane" ;;
			second_pane)   tmuxp split-window -d -t "$session:0" ;;
			second_window) tmuxp new-window -d -t "$session:1" ;;
		esac
		note_pane "$session" "$pane" "$job"
	done
	lone_snapshot "$@"
}
_runs_sleep() { [ "$(pane_value "$1" '#{pane_current_command}')" = sleep ]; }

assert_all_survive() { # label session...
	local label="$1" session; shift
	for session in "$@"; do
		assert_survives "$session" "$label: the pane is kept ($session)"
		assert_started "saved_$session" 0 "$label: its saved program is not started ($session)"
		case "$session" in
			program|own_program) assert_eq "$(lines_read_by "live_$session")" "0" "$label: nothing is typed into the program ($session)" ;;
		esac
	done
}

by_name() {
	local batch
	for batch in "program background redirected stopped own_shell own_program" \
		"replaced second_pane second_window group linked"; do
		new_used $batch
		appear_aged "${batch%% *}" 2
		restore_side_by_side "quiet @" $batch
		assert_all_survive "by name" $batch
		assert_young "by name" $batch
		end_case "by name"
	done
}

all_sessions() {
	new_used background own_program second_window group
	appear_aged background 2
	restore_run all quiet all
	assert_all_survive "all" background own_program second_window group
	assert_young "all" background own_program second_window group
	end_case "all"
}

# --- the restore key, pressed by a client ---
restore_key() {
	local session
	for session in background own_program; do
		new_used "$session"
		start_client "$session"
		appear_aged "$session" 2
		restore_by_key "key ($session)"
		assert_all_survive "key" "$session"
		assert_young "key" "$session"
		end_client
		end_case "key"
	done
}

# --- the plugin's own hook, more than 5 s after the session was created ---
hook_after_five_seconds() {
	new_used program background stopped
	appear_aged program 6
	restore_side_by_side "_hook _session_id=% quiet" program background stopped
	assert_all_survive "hook, 6 s old" program background stopped
	end_case "hook, 6 s old"
}

# --- within 5 s, a hook ignores other processes, and nothing else ---
hook_within_five_seconds() {
	local batch
	for batch in "own_shell own_program replaced" "second_pane second_window group linked"; do
		new_used $batch
		freeze_aged "${batch##* }" 4
		restore_side_by_side "_hook _session_id=% quiet" $batch
		assert_all_survive "hook, 4 s old" $batch
		end_case "hook, 4 s old"
	done
}

id_without_hook() {
	new_used background
	appear_aged background 2
	restore_run id "_session_id=$(id_of background)" quiet
	assert_all_survive "by id, without _hook" background
	assert_young "by id, without _hook" background
	end_case "by id, without _hook"
}

processes_unknown() {
	new_idle idle
	note_pane idle "$pane"
	lone_snapshot idle
	si_ps fail
	restore_run unknown quiet idle
	assert_all_survive "ps fails" idle
	assert_young "ps fails" idle
	end_case "ps fails"
}

never_overwrite() {
	tmuxp set -g @persist-never-overwrite on
	new_idle idle
	note_pane idle "$pane"
	lone_snapshot idle
	restore_run name quiet idle
	assert_all_survive "never-overwrite, by name" idle
	end_case "never-overwrite, by name"
	new_idle idle
	note_pane idle "$pane"
	lone_snapshot idle
	restore_run hook _hook "_session_id=$(id_of idle)" quiet
	assert_all_survive "never-overwrite, hook" idle
	end_case "never-overwrite, hook"
	tmuxp set -g @persist-never-overwrite ""
}

restore_setup
assert_ps_works
run_cases by_name all_sessions restore_key hook_after_five_seconds \
	hook_within_five_seconds id_without_hook processes_unknown never_overwrite
restore_teardown
finish
