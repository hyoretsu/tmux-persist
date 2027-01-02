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
		assert_eq "$(marker)" "done" "$label: the marker says that it is done"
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
		assert_eq "$(marker)" "done" "$label: the marker says that it is done"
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
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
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

# The load and its restore end by TERM in the second session, which has one pane by then.
# KILL is in killed_and_saved.
killed() {
	local label="the restore is killed" first before
	new_server
	lone_snapshot a_first
	three_pane_snapshot b_second second
	lone_snapshot c_third
	si_hold point load before 'tmux *split-window*'
	start_group load "$PLUGIN_DIR/persist.tmux"
	if held_at point; then
		kill_group "$started" TERM
		finish_children load
	fi
	finish_run load
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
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

# Auto-restore is off. While the first session is restored, a client opens a later one, and
# automatic saves run: by command, when a client detaches, and when a session closes.
saved_meanwhile() {
	local label="during the restore" by signal last number=0
	new_server
	tmuxp set -g @persist-save-on-exit on
	lone_snapshot a_first
	two_window_snapshot m_later
	last="$(last_of m_later)"
	si_hold first load before 'tmux *new-session*'
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at first; then
		assert_eq "$(marker)" 1 "$label: the marker says that the restore runs"
		tmuxp new-session -d -s m_later -x 80 -y 24
		# As with Ctrl-C. Then the startup restore still has its work to do.
		for signal in INT TERM; do
			si_hold "$signal" "by_hand_$signal" before 'tmux *new-session*'
			start_group "by_hand_$signal" "$RESTORE" all
			if held_at "$signal"; then kill_group "$started" "$signal"; fi
			finish_run "by_hand_$signal"
			finish_children "by_hand_$signal"
			assert_eq "$(marker)" 1 "$label, restore.sh all ended by $signal: the marker stays"
		done
		for by in "save.sh quiet all" client-detached session-closed; do
			number=$((number + 1))
			save_by "$by" "unsaved_$number"
			assert_eq "$(last_of m_later)" "$last" "$label, $by: the snapshot of the later session stays"
		done
		si_go first
	fi
	finish_run load
	assert_started_once "$label" saved_a_first m_later_0 m_later_1
	assert_eq "$(listing m_later)" "0.0 first 11|1.0 second 01|" "$label: the windows of the later session come back"
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"

	label="after the restore"
	tmuxp new-window -d -t "$(id_of unsaved_1):"
	assert_saves "$label" unsaved_1
	lone_snapshot opened_later
	tmuxp new-session -d -s opened_later -x 80 -y 24
	assert_saves "$label" opened_later
	si_clock epoch +90
	tmuxp new-window -d -t "$(id_of m_later):"
	assert_saves "$label, a minute later" m_later
	end_startup_case "$label"
}
# A new session without a snapshot is saved also now, which proves that the save has run.
save_by() { # "save.sh quiet all"|hook, new session
	local hook
	tmuxp new-session -d -s "$2" -x 80 -y 24
	case "$1" in
		save*) run save "$SAVE" quiet all ;;
		*)
			hook="$(tmuxp show-hooks -g "$1" | sed -n "s/^$1\(\[0\]\)* //p")"
			assert_contains "$hook" "save.sh quiet all" "setup: the hook for $1"
			tmuxp set-hook -g "$1" "${hook%\"}; touch '$WORK/hook-ended'\""
			if [ "$1" = session-closed ]; then
				tmuxp new-session -d -s closing -x 80 -y 24
				tmuxp kill-session -t "$(id_of closing):"
			else
				attach_control_client m_later
				tmuxp detach-client -s "$(id_of m_later):"
				detach_all_control_clients
			fi
			poll_until 20 test -e "$WORK/hook-ended" || _ko "$1: the hook ends"
			rm -f "$WORK/hook-ended" ;;
	esac
	assert_ne "$(last_of "$2")" "" "during the restore, $1: a session without a snapshot is saved"
}

# The same for "restore.sh all" by hand, without a startup restore. Auto-restore is off.
by_hand_meanwhile() {
	local label="restore.sh all by hand" last key_last
	new_server off
	lone_snapshot a_first by_key
	two_window_snapshot m_later
	last="$(last_of m_later)"
	si_hold first all before 'tmux *new-session*'
	start_restore_run all quiet all
	if held_at first; then
		new_idle m_later by_key unsaved
		next_second
		run save "$SAVE" quiet all
		assert_ne "$(last_of unsaved)" "" "$label: a session without a snapshot is saved meanwhile"
		assert_eq "$(last_of m_later)" "$last" "$label: the snapshot of a later session stays"
		tmuxp new-window -d -t "$(id_of by_key):"
		key_last="$(last_of by_key)"
		next_second
		run key "$SAVE" by_key
		assert_ne "$(last_of by_key)" "$key_last" "$label: a save by hand is stored meanwhile"
		si_go first
	fi
	finish_run all
	assert_started_once "$label" saved_a_first m_later_0 m_later_1
	assert_eq "$(listing m_later)" "0.0 first 11|1.0 second 01|" "$label: the windows of the later session come back"
	end_by_hand "$label"
}
# What a restore by hand leaves behind must not pause the saves of sessions opened later,
# nor count as the startup restore of this server.
end_by_hand() { # label
	lone_snapshot opened_later
	new_idle opened_later
	assert_saves "$1, afterwards" opened_later
	assert_eq "$(marker)" "" "$1, afterwards: $MARKER is not set"
	end_startup_case "$1"
}
# Nothing will restore the other sessions then, as if it had not been started.
by_hand_ended() {
	local label signal
	for signal in INT TERM KILL; do
		label="restore.sh all by hand, ended by $signal"
		new_server off
		lone_snapshot a_first
		si_hold first all before 'tmux *new-session*'
		start_group all "$RESTORE" quiet all
		if held_at first; then
			kill_group "$started" "$signal"
			finish_children all
		fi
		finish_run all
		assert_only_sessions "$label"
		end_by_hand "$label"
	done
}

# After KILL, the number of its process can go to another program. This one has all words of
# the restore's command line, and was started later.
by_hand_number_reused() {
	local label="restore.sh all by hand" began killed other option=@persist-restoring-all value
	new_server off
	lone_snapshot a_first m_later
	began="$(date +%s)"
	si_hold begun all before 'tmux *'
	start_group all "$RESTORE" quiet all
	killed="$started"
	if held_at begun; then
		echo "$killed @$began bash $RESTORE quiet all" > "$WORK/processes"
		si_ps terminal "$WORK/processes"
		next_gate begun first all before 'tmux *new-session*'
		new_idle m_later
		assert_skips "$label, while it works" m_later
		si_clock epoch +600
		assert_skips "$label, after ten minutes of work" m_later
		kill_group "$killed"
		finish_children all
	fi
	finish_run all
	value="$(tmuxp show-options -gqv "$option")"
	assert_contains "$value" "$killed" "setup: $option has the number of the killed restore"
	/bin/sleep 300 &
	other=$!
	tmuxp set -g "$option" "${value//$killed/$other}"
	echo "$other @$((began + 590)) vim $RESTORE quiet all" > "$WORK/processes"
	assert_saves "$label, killed, and another program has its number" m_later
	kill "$other"
	wait "$other" 2>/dev/null
	end_startup_case "$label"
}

# Two runs by hand. The first one does not know m_later, and ends first.
by_hand_twice() {
	local label="restore.sh all by hand, twice"
	new_server off
	lone_snapshot a_first
	si_hold first one before 'tmux *new-session*'
	start_restore_run one quiet all
	if held_at first; then
		lone_snapshot m_later
		si_hold second two before 'tmux *new-session*'
		start_restore_run two quiet all
		if held_at second; then
			si_go first
			finish_run one
			new_idle m_later
			assert_skips "$label, the first one has ended" m_later
			si_go second
		fi
		finish_run two
	fi
	finish_run one
	assert_started_once "$label" saved_a_first saved_m_later
	end_by_hand "$label"
}

# With KILL, nothing can say that the restore has ended.
killed_and_saved() {
	local label="after a killed restore" first
	new_server
	lone_snapshot a_first by_key by_all opened_later
	si_hold point load before 'tmux *new-session*'
	start_group load "$PLUGIN_DIR/persist.tmux"
	if held_at point; then
		kill_group "$started"
		finish_children load
	fi
	finish_run load
	load again
	assert_eq "$(marker)" 1 "$label, loaded again: the marker stays as it was"
	assert_only_sessions "$label, loaded again"
	tmuxp new-session -d -s by_key -x 80 -y 24
	assert_skips "$label" by_key
	next_second
	first="$(last_of by_key)"
	run key "$SAVE" by_key
	assert_ne "$(last_of by_key)" "$first" "$label: a save by hand stores by_key"
	tmuxp new-window -d -t "$(id_of by_key):"
	assert_saves "$label and a save by hand" by_key

	new_idle by_all
	assert_skips "$label" by_all
	restore_run all quiet all
	assert_started_once "$label, restore.sh all" saved_by_all
	assert_eq "$(marker)" "done" "$label, restore.sh all: the marker says that it is done"
	tmuxp kill-session -t "$(id_of opened_later):"
	tmuxp new-session -d -s opened_later -x 80 -y 24
	assert_saves "$label and restore.sh all" opened_later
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
	assert_eq "$(marker)" "done" "$label: the startup restore runs"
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
	assert_eq "$(marker)" "" "$label: $MARKER is not set"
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
	tmuxp set -g @persist-auto-restore off
	load again
	lone_snapshot two
	tmuxp new-session -d -s two -x 80 -y 24
	assert_saves "$label, auto-restore off" two
	assert_eq "$(marker)" "" "$label, auto-restore off: $MARKER is not set"
	tmuxp set -g @persist-auto-restore on
	load on
	tmuxp new-session -d -s one -x 80 -y 24
	assert_started_once "$label: auto-restore works" saved_one
	poll_until 10 _is_finished one || _ko "$label: the hook's restore ends"
	end_startup_case "$label"
}
_is_finished() { [[ "$(state_of "$1")" == done-* ]]; }

startup_setup
run_cases option_values which_servers nothing_saved names_and_damage live_sessions \
	killed saved_meanwhile by_hand_meanwhile by_hand_ended by_hand_number_reused by_hand_twice \
	killed_and_saved other_restores option_off
restore_teardown
finish
