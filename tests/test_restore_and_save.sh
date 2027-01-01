#!/usr/bin/env bash
# Real saves and real restores together. At the same time: what is saved stays complete.
# One after the other: every name comes back with its own pane. Before merging: ROUNDS=50
# ONLY=saves_and_restores, and ROUNDS=1 ONLY=saved_and_restored, which then takes all names.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- saves and restores at the same time ---
# What a save stored for a session of two_window_snapshot.
saved_fault() { # session
	local folder="$WORK/unpacked" number got
	unpack_for_test "$DIR/$(last_of "$1")" "$folder" || { echo "cannot be unpacked"; return; }
	got="$(awk -F'\t' '$1 == "pane" { sub(/.*prog /, "", $11); print $3 "." $6 " " $11 }' "$folder/layout" | tr '\n' '|')"
	[ "$got" = "0.0 $1_0|1.0 $1_1|" ] || { echo "panes: $got"; return; }
	for number in 0 1; do
		grep -q "OWN_$1_$number" "$folder/pane_contents/pane-$1:$number.0" || { echo "no text of $number"; return; }
	done
}
_both_shown() { screen "$1:0.0" | grep -q "OWN_$1_0" && screen "$1:1.0" | grep -q "OWN_$1_1"; }
saves_and_restores() {
	local round session label before
	tmuxp set -g @persist-processes '"~prog->prog *"'
	for session in cross1 cross2; do two_window_snapshot "$session"; done
	restore_run first quiet all
	for ((round = 1; round <= ${ROUNDS:-4}; round++)); do
		label="save and restore, round $round"
		for session in cross1 cross2; do
			wait_started "${session}_0"; wait_started "${session}_1"
			poll_until 10 _both_shown "$session"
			set_state "$session" done
		done
		tmuxp kill-session -t cross2
		grep -v '^cross2' "$WORK/starts" > "$WORK/kept"
		cat "$WORK/kept" > "$WORK/starts"
		new_word change
		type_line cross1:0 "$word"
		next_second
		if [ $((round % 2)) = 0 ]; then
			# The save sees a session that the restore is about to complete. No other session
			# is live and has a snapshot, so the gates are those of this one.
			check_folders
			rm -f "$DIR"/_bootstrap_*
			tmuxp kill-window -t cross1:1
			grep -v '^cross[12]_1' "$WORK/starts" > "$WORK/kept"
			cat "$WORK/kept" > "$WORK/starts"
			si_hold claimed restore after 'tmux *if-shell*@persist-session*restoring*'
			si_hold checking save before 'tar c*'
			start_run save "$SAVE" quiet cross1
			held_at checking
			start_restore_run restore quiet all
			held_at claimed && si_go checking
			finish_run save
			si_go claimed
			finish_run restore
		else
			start_run save "$SAVE" quiet all
			start_restore_run restore quiet all
			finish_run save
			finish_run restore
		fi
		for session in cross1 cross2; do assert_eq "$(saved_fault "$session")" "" "$label: $session is saved with everything"; done
		assert_started_once "$label" cross1_1 cross2_0 cross2_1
		si_check "$label"
		si_reset
		si_ps terminal
	done
	# The saves above may all have been skipped. This one proves that they could be stored.
	set_state cross1 done
	new_word change
	type_line cross1:0 "$word"
	next_second
	before="$(last_of cross1)"
	run save "$SAVE" quiet cross1
	assert_ne "$(last_of cross1)" "$before" "save and restore, afterwards: a save is stored"
	assert_eq "$(saved_fault cross1)" "" "save and restore, afterwards: with everything"
	tmuxp set -g @persist-processes prog
	end_case "save and restore"
}

# --- names ---
_same_text() { screen "$(live_panes "$1" | head -1)" | grep -q "^$2\$"; } # session text
saved_and_restored() {
	local names=() name number batch
	load_with_hook
	tmuxp set -g @persist-processes '"~prog->prog *"'
	for batch in 1 2 3; do
		case "$batch" in
			1) set -- 1 edit foo foobar a.b a:b '$x' =x +1 ;;
			2) set -- -x -n 'my proj' 'back\slash' '{last}' @at %pc 'a#{pid}' 'b##c' ;;
			3) set -- 'c#S' 'e#[x]' 'end;' '$x\y;' ;;
		esac
		names=()
		for name in "$@"; do
			reported_name "$name"
			# tmux up to 3.6 may show two of them as the same name
			[[ "$(printf '|%s|' "${names[@]}")" == *"|$reported|"* ]] || names[${#names[@]}]="$reported"
		done
		for name in "${names[@]}"; do
			number="$(tmuxp new-session -d -P -F '#{session_id}' -s naming -x 80 -y 24)"
			case "$name" in *\;) tmuxp set-option -t "$number:" @typed "${name%;}\\;" ;; *) tmuxp set-option -t "$number:" @typed "$name" ;; esac
			tmuxp rename-session -t "$number:" '#{@typed}'
			[ "$(id_of "$name")" = "$number" ] || {
				tmuxp set-option -t "$number:" @typed "$(printf '%s' "$name" | sed 's/\\\(.\)/\1/g; s/;$/\\;/')"
				tmuxp rename-session -t "$number:" '#{@typed}'
			}
		done
		for ((number = 0; number < ${#names[@]}; number++)); do
			pane="$(live_panes "${names[$number]}")"
			[ -n "$pane" ] || { _ko "setup: session ${names[$number]}"; continue; }
			wait_prompt "$pane"
			type_line "$pane" "echo OWN_$number"
			run_program "$pane" "real$number"
		done
		wait_hooks "$((${#names[@]} * 2))"
		run save "$SAVE" all
		kill_sessions
		: > "$WORK/starts"
		: > "$WORK/hooks"
		restore_run all quiet all
		wait_hooks "${#names[@]}"
		for ((number = 0; number < ${#names[@]}; number++)); do
			assert_started_once "saved and restored, ${names[$number]}" "real$number"
			_same_text "${names[$number]}" "OWN_$number" && _ok "saved and restored, ${names[$number]}: its own text" || _ko "saved and restored, ${names[$number]}: its own text"
		done
		assert_only_sessions "saved and restored, batch $batch" "${names[@]}"
		end_case "saved and restored, batch $batch"
		[ -n "$ROUNDS" ] || break
	done
	tmuxp set -g @persist-processes prog
	unload_hook
}

restore_setup
run_cases saves_and_restores saved_and_restored
restore_teardown
finish
