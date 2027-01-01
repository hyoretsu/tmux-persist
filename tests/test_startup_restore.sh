#!/usr/bin/env bash
# What a restore at the start of the server brings back, on which servers, and how it gets
# on with other restores.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"
source "$(dirname "$0")/helpers/startup_fixture.sh"

option_values() {
	local label value session time
	new_server
	lone_snapshot one two
	for value in unset off "" yes 1 ON "on "; do
		label="the option is '$value'"
		if [ "$value" = unset ]; then tmuxp set -gu "$OPTION"; else tmuxp set -g "$OPTION" "$value"; fi
		plain_run load "$PLUGIN_DIR/persist.tmux"
		assert_not_restored "$label"
	done
	end_startup_case "$label"

	for value in off on; do
		label="the option is 'on', auto-restore is $value"
		new_server
		lone_snapshot one two
		if [ "$value" = off ]; then
			# The newest latest snapshot sets the age limit, so neither is too old (X4).
			label="$label, all snapshots are 30 days old"
			time=$(($(date +%s) - 2592000))
			for session in one two; do time_snapshot "$(last_of "$session")" "$time"; done
		fi
		count_restores
		tmuxp set -g @persist-auto-restore "$value"
		load
		assert_restored "$label" one two
		assert_eq "$(restores_begun)" 2 "$label: each session is restored once"
		assert_eq "$(marker)" 1 "$label: the marker is set"
		assert_limit "$label"
		assert_within_limit "$label"
		assert_prints_nothing "$label"
		for session in one two; do
			assert_file "$DIR/$(last_of "$session")" "$label: the latest snapshot stays ($session)"
		done
		end_startup_case "$label"
	done
}

which_servers() {
	local label socket
	mkdir "$WORK/default" || stop_file "cannot make a folder"
	for socket in "-L other" "$WORK/default/other" "$WORK/s/my-default" "$WORK/s/default"; do
		end_server
		remove_case_files
		case "$socket" in
			-L*) label="on tmux -L other"; start_named_server other ;;
			*) label="on tmux -S <dir>${socket#"$WORK"}"; STARTUP_SOCKET="$socket"; start_server ;;
		esac
		STARTUP_SOCKET=""
		tmuxp set -g "$OPTION" on
		lone_snapshot one
		load
		if [ "$socket" = "$WORK/s/default" ]; then assert_restored "$label" one; else
			assert_not_restored "$label"
			si_clock epoch +90
			load late
			assert_eq "$(run_messages late)" "" "$label: there is no message after a minute"
		fi
		end_startup_case "$label"
	done
}

nothing_saved() {
	local label
	for label in "an empty folder" "no folder"; do
		end_server
		remove_case_files
		if [ "$label" = "no folder" ]; then
			start_with_plugin "set -g $OPTION on" "set -g @persist-dir '$WORK/none'"
			tmuxp set -g @persist-dir "$DIR"
		else
			start_with_plugin "set -g $OPTION on"
		fi
		assert_only_sessions "$label"
		assert_eq "$(run_messages -)" "" "$label: there is no message"
		assert_limit "$label"
		assert_within_limit "$label"
		end_startup_case "$label"
	done
}

# A real start, with names that are also words or need care.
names_and_damage() {
	local label="at a real start" name number=0 programs=() before
	end_server
	remove_case_files
	for name in all quiet "my proj" 7; do
		number=$((number + 1))
		begin_snapshot "$name"
		add_window 0 saved 1 '*'
		add_pane 0 0 "prog name_$number" "" 1
		end_snapshot
		programs+=("name_$number")
	done
	lone_snapshot broken ancient
	damage_snapshot "$(last_of broken)"
	age_snapshot "$(last_of ancient)" 2592000
	start_with_plugin "set -g $OPTION on"
	assert_only_sessions "$label" all quiet "my proj" 7
	assert_started_once "$label" "${programs[@]}"
	assert_eq "$(run_messages -)" "" "$label: there is no message"
	assert_eq "$(tmuxp list-panes -a -F '#{pane_in_mode}' | sort -u)" 0 "$label: tmux shows no output of the load"

	label="restore.sh all after it"
	before="$(fingerprint)"
	restore_run all all
	assert_contains "$(run_messages all)" "'broken' was not restored" "$label: the message names the damaged snapshot"
	assert_contains "$(run_messages all)" "'ancient' skipped" "$label: the message names the old one"
	assert_eq "$(fingerprint)" "$before" "$label: nothing changes"
	assert_started_once "$label" "${programs[@]}"
	end_startup_case "$label"
}

# Only what may be replaced is replaced (S3.1), and a save right after it stores nothing
# incomplete (X3).
live_sessions() {
	local label="sessions are live already" session lasts=""
	new_server
	new_idle program background young
	run_program "$(live_panes program)" live
	note_pane program "$(live_panes program)" "$job"
	run_background_job "$(live_panes background)"
	note_pane background "$(live_panes background)" "$job"
	lone_snapshot program background young closed
	for session in program background young closed; do lasts="$lasts $(last_of "$session")"; done
	load
	assert_survives program "$label: a pane with a program is kept"
	assert_survives background "$label: a pane with a background job is kept"
	assert_started saved_program 0 "$label: nothing is started in its place"
	assert_started saved_background 0 "$label: nothing is started in its place either"
	assert_started_once "$label" saved_young saved_closed
	assert_only_sessions "$label" program background young closed
	run save "$SAVE" quiet all
	assert_eq " $(last_of young) $(last_of closed)" "$(echo "$lasts" | cut -d' ' -f1,4,5)" "$label: a save right after it changes nothing"
	end_startup_case "$label"
}

# The load and its restore are killed in the second session, which has one pane by then.
killed() {
	local label="the restore is killed" first before
	new_server
	lone_snapshot a_first
	three_pane_snapshot b_second second
	lone_snapshot c_third
	si_hold point load before 'tmux *split-window*'
	start_group load "$PLUGIN_DIR/persist.tmux"
	if held_at point; then
		kill_group "$started"
		finish_children load
	fi
	finish_run load
	assert_only_sessions "$label" a_first b_second
	assert_started_once "$label" saved_a_first
	first="$(live_panes b_second)"
	[ -z "$first" ] || wait_prompt "$first"
	before="$(fingerprint)"
	load again
	assert_eq "$(fingerprint)" "$before" "$label: loading again changes nothing"
	assert_eq "$(starts_of second_0_1)$(starts_of second_1_0)$(starts_of saved_c_third)" 000 "$label: loading again starts nothing"

	label="restore.sh all after a killed restore"
	restore_run all quiet all
	assert_only_sessions "$label" a_first b_second c_third
	assert_started_once "$label" saved_a_first second_0_1 second_1_0 saved_c_third
	assert_started second_0_0 0 "$label: nothing is typed into the pane from before"
	assert_eq "$(live_panes b_second | grep -c .)" 3 "$label: the missing panes are added"
	assert_contains " $(live_panes b_second | tr '\n' ' ')" " ${first:-none} " "$label: the pane from before is kept"
	assert_says all "prog second_0_0" "$label: the uncertain program is reported"
	end_startup_case "$label"
}

# tmux-continuum with @continuum-restore calls the script in this option. Some users call
# "restore.sh quiet all" in their config.
continuum() { local script="$(tmuxp show-options -gqv @resurrect-restore-script-path)"; run "$1" "${script:-no-script}"; }
other_restores() {
	local label="@continuum-restore comes second" before
	new_server
	tmuxp set -g @continuum-restore on
	lone_snapshot one two
	load
	assert_restored "$label" one two
	before="$(fingerprint)"
	continuum other
	assert_eq "$(fingerprint)" "$before" "$label: it changes nothing"
	assert_restored "$label, afterwards" one two
	end_startup_case "$label"

	# The script of @continuum-restore does the same.
	label="another restore comes first"
	new_server off
	lone_snapshot one two
	load
	restore_run other quiet all
	assert_restored "$label" one two
	before="$(fingerprint)"
	tmuxp set -g "$OPTION" on
	load again
	assert_eq "$(marker)" 1 "$label: the startup restore runs"
	assert_eq "$(fingerprint)" "$before" "$label: it changes nothing"
	assert_restored "$label, afterwards" one two
	end_startup_case "$label"

	label="both at the same time"
	new_server
	lone_snapshot one two
	si_hold second load before 'tmux *new-session*'
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at second; then
		restore_run other quiet all
		si_go second
	fi
	finish_run load
	assert_restored "$label" one two
	end_startup_case "$label"

	label="the user's own restore in the config, option off"
	end_server
	remove_case_files
	lone_snapshot one two
	start_with_plugin "run-shell '$RESTORE quiet all'"
	assert_restored "$label" one two
	assert_eq "$(run_messages -)" "" "$label: there is no message"
	end_startup_case "$label"
}

# With the option off, a load has the effects that it had before there was one.
option_off() {
	local label="a load with the option off" before
	local scripts="$PLUGIN_DIR/scripts"
	new_server off
	tmuxp set -gu "$OPTION"
	tmuxp set -gu @persist-auto-restore
	tmuxp set -gu @persist-save-on-exit
	lone_snapshot one
	before="$(tmuxp show-options -g | grep '^@' | sort)"
	load
	assert_eq "$(tmuxp show-options -g | grep '^@' | sort | comm -13 <(echo "$before") - | tr -d '"' | grep -v '^@persist-strategy-\|^@persist-restore-cutoff [0-9]*$')" \
"@persist-marks 1
@persist-restore-script-path $scripts/restore.sh
@persist-save-script-path $scripts/save.sh
@resurrect-restore-script-path $scripts/continuum_restore_compat.sh
@resurrect-save-script-path $scripts/continuum_save_compat.sh" "$label: it sets these options"
	assert_eq "$(tmuxp show-hooks -g | sed -n 's/^\([a-z-]*\)\(\[0\]\)* .*'"${PLUGIN_DIR//\//\\/}"'.*/\1/p' | sort | tr '\n' ' ')" \
		"client-detached session-closed session-created " "$label: it sets these hooks"
	assert_eq "$(tmuxp list-keys | grep -c "$scripts/")" 2 "$label: it binds two keys"
	assert_eq "$(run_messages load)" "" "$label: there is no message"
	assert_prints_nothing "$label"
	assert_not_restored "$label"
	tmuxp new-session -d -s one -x 80 -y 24
	assert_started_once "$label: auto-restore works" saved_one
	poll_until 10 _is_finished one || _ko "$label: the hook's restore ends"
	end_startup_case "$label"
}
_is_finished() { [[ "$(state_of "$1")" == done-* ]]; }

startup_setup
run_cases option_values which_servers nothing_saved names_and_damage live_sessions \
	killed other_restores option_off
restore_teardown
finish
