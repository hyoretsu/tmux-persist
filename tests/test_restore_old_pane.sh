#!/usr/bin/env bash
# The old pane of a session is removed once its saved panes are there. Nothing else moves
# or goes away with it.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# Two windows with two panes each. A pane has the id of its program as its title.
four_pane_snapshot() { # session first-window second-window
	local window index
	begin_snapshot "$1"
	add_window "$2" "w$2" 1 '*'
	add_window "$3" "w$3"
	for window in "$2" "$3"; do
		for index in 0 1; do
			add_pane "$window" "$index" "prog p_${window}_$index" "" "$((index == 0))" "p_${window}_$index"
		done
	done
	end_snapshot
}
# "<window>.<pane> <window name> <title> <what runs in it>", for each pane
contents() { # session
	local id place
	list_panes_of "$1" '#{pane_id} #{window_index}.#{pane_index} #{window_name} #{pane_title}' | while read -r id place; do
		echo "$place $(screen "$id" | sed -n 's/^RUN_//p')"
	done
}
renumber_options() { echo "global $(tmuxp show-options -gv renumber-windows), own '$(tmuxp show-options -qv -t "$1:" renumber-windows)'"; } # session
renumbered() {
	local where windows label expected before window index
	tmuxp set -g base-index 1
	for where in "for all sessions" "for this session" "for all but this session" "no session yet"; do
		for windows in "0 1" "5 6"; do
			label="renumber-windows $where, saved windows $windows"
			four_pane_snapshot many $windows
			if [ "$where" != "no session yet" ]; then
				new_idle many
				note_pane old "$pane"
			fi
			case "$where" in
				"for this session") tmuxp set -t many: renumber-windows on ;;
				*) tmuxp set -g renumber-windows on ;;
			esac
			[ "$where" != "for all but this session" ] || tmuxp set -t many: renumber-windows off
			[ "$where" = "no session yet" ] && before="global on, own ''" || before="$(renumber_options many)"
			restore_run many quiet many
			expected=""
			for window in $windows; do
				for index in 0 1; do
					wait_started "p_${window}_$index"
					expected="$expected$window.$index w$window p_${window}_$index p_${window}_$index|"
				done
			done
			[ "$where" = "no session yet" ] || assert_removed old "$label: the old pane is replaced"
			assert_eq "$(contents many | tr '\n' '|')" "$expected" "$label: every pane is in its window"
			assert_eq "$(renumber_options many)" "$before" "$label: the option is unchanged"
			tmuxp set -gu renumber-windows
			end_case "$label"
		done
	done
	tmuxp set -gu base-index
}

# The session must not end with the old pane.
first_pane_closes() {
	local label="the restored pane closes right before the old one is removed" id new
	new_idle last
	id="$(id_of last)"
	note_pane old "$pane"
	lone_snapshot last
	si_hold removal last before 'tmux *kill-[pw]*'
	start_restore_run last quiet last
	if held_at removal; then
		new="$(live_panes last | grep -vx "$pane")"
		assert_eq "$(echo "$new" | grep -c '^%')" 1 "setup: one restored pane"
		tmuxp kill-pane -t "$new"
		si_go removal
	fi
	finish_run last
	assert_eq "$(id_of last)" "$id" "$label: the session stays"
	assert_survives old "$label: the old pane stays"
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases renumbered first_pane_closes
restore_teardown
finish
