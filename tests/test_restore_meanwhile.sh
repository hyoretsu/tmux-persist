#!/usr/bin/env bash
# What a restore does if something changes while it runs, and when it is asked for again
# right after it: nothing in use is touched, and nothing that is lost counts as restored.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

pane_of_window() { list_panes_of "$1" '#{window_index} #{pane_id}' | sed -n "s/^$2 //p"; } # session window

# --- a restored pane that the user has started to use ---
program_in_new_pane() {
	local label="the user starts a program in a restored pane"
	two_window_snapshot used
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
	assert_eq "$(lines_read_by live)" 0 "$label: nothing is typed into it"
	assert_survives used "$label: the pane is unchanged"
	assert_started used_0 0 "$label: the saved program of that pane is not started"
	end_case "$label"
}

# In the second pane, while the command of the first is typed.
program_while_typing() {
	local label="the user starts a program while another pane's command is typed"
	two_window_snapshot used
	si_hold typing used before 'tmux *send-keys*prog used_0*'
	start_restore_run used quiet used
	if held_at typing; then
		pane="$(pane_of_window used 1)"
		wait_prompt "$pane"
		run_program "$pane" live
		note_pane used "$pane" "$job"
		si_go typing
	fi
	finish_run used
	assert_started_once "$label" used_0
	assert_eq "$(lines_read_by live)" 0 "$label: nothing is typed into it"
	assert_survives used "$label: the pane is unchanged"
	assert_started used_1 0 "$label: the saved program of that pane is not started"
	end_case "$label"
}

# --- another server that uses the same session id ---
_server_gone() { _ended "$SERVER_PID"; }
id_on_another_server() {
	local name label first_id try before
	for name in other late; do
		label="another server has the id of the new session, named $name"
		begin_snapshot late
		add_window 3 saved 1 '*'
		add_pane 3 0 "prog saved_late" "" 1 titled
		end_snapshot
		si_hold created late after 'tmux *new-session*'
		start_restore_run late quiet late
		if held_at created; then
			first_id="$(id_of late)"
			tmuxp kill-server
			poll_until 10 _server_gone || _ko "setup: the server ends"
			start_server
			for try in {1..50}; do
				new_idle "$name"
				[ "$(id_of "$name")" != "$first_id" ] || break
				tmuxp kill-session -t "$(id_of "$name"):"
			done
			run_program "$pane" live
			note_pane other "$pane" "$job"
			assert_eq "$(id_of "$name")" "$first_id" "setup: the same id"
			before="$(fingerprint)"
			si_go created
		fi
		finish_run late
		assert_survives other "$label: its pane is unchanged"
		assert_eq "$(fingerprint)" "$before" "$label: nothing is changed"
		end_case "$label"
	done
}

# --- once more, after the restored program has ended ---
restored_again() {
	local label how state
	for how in "by name" all key "in a session of the user"; do
		label="restored again, $how"
		lone_snapshot again
		if [ "$how" = "in a session of the user" ]; then
			new_idle again
			note_pane old "$pane"
		fi
		restore_run first quiet again
		wait_started saved_again
		[ "$how" != "in a session of the user" ] || assert_removed old "$label: the first restore replaces the pane"
		pane="$(live_panes again)"
		tmuxp send-keys -t "$pane" C-d
		wait_prompt "$pane"
		note_pane again "$pane"
		state="$(state_of again)"
		assert_contains "$state" "done-" "$label: the first restore is complete"
		case "$how" in
			"by name"|"in a session of the user") restore_run second quiet again ;;
			all) restore_run second quiet all ;;
			key) start_client again; restore_by_key "$label"; end_client ;;
		esac
		assert_young "$label" again
		assert_survives again "$label: the pane is kept"
		assert_started saved_again 1 "$label: the program is not started again"
		assert_eq "$(state_of again)" "$state" "$label: the same state"
		[ "$how" = key ] || assert_says second "prog saved_again" "$label: the program is reported"
		end_case "$label"
	done
}

# --- a pane that was there before and goes away ---
old_pane_goes_away() {
	local label="a pane goes away while an interrupted restore is completed" found
	begin_snapshot rest
	for found in 0 1 2; do
		add_window "$found" "w$found" "$((found == 0))"
		add_pane "$found" 0 "" "" 1
	done
	end_snapshot
	new_idle rest
	tmuxp new-window -d -t rest:1
	set_state rest unfinished
	si_hold window rest before 'tmux *new-window*'
	start_restore_run rest quiet rest
	if held_at window; then
		tmuxp kill-window -t rest:0
		si_go window
	fi
	finish_run rest
	case "|$(listing rest)" in
		*"|0.0 "*) _ok "$label: it is created again" ;;
		*)
			assert_eq "$(state_of rest)" unfinished "$label: the state is unfinished"
			assert_says rest rest "$label: the session is reported" ;;
	esac
	assert_contains "$(listing rest)" "2.0 w2" "$label: the missing window is created"
	end_case "$label"
}

# --- a disk that is full once the snapshot is unpacked ---
# Only copies into a file fail. The panes show their text on a terminal.
write_full_disk() {
	cat > "$WORK/bin/cat" <<EOF
#!/bin/bash
[ -e "$WORK/disk-full" ] && [ -f /dev/fd/1 ] || exec /bin/cat "\$@"
echo "\$*" >> "$WORK/disk-full"
/bin/cat "\$@" | /usr/bin/head -c 3
echo "cat: No space left on device" >&2
exit 1
EOF
	cat > "$WORK/bin/cp" <<EOF
#!/bin/bash
[ -e "$WORK/disk-full" ] || exec /bin/cp "\$@"
echo "\$*" >> "$WORK/disk-full"
printf OWN > "\${!#}"
echo "cp: No space left on device" >&2
exit 1
EOF
	chmod +x "$WORK/bin/cat" "$WORK/bin/cp"
}
_no_text_files() { [ -z "$(find "$DIR" -name 'pane-*' 2>/dev/null)" ]; }
shows_text() { screen "$(pane_of_window full "$1")" | grep -qx "OWN_full_$1"; } # window
disk_full() {
	local label which windows window copied
	for which in "a new session" "a live session"; do
		label="the disk is full when the texts are copied, $which"
		windows="0 1"
		two_window_snapshot full
		if [ "$which" = "a live session" ]; then
			windows=1
			new_idle full
			run_program "$pane" live
			note_pane full "$pane" "$job"
		fi
		write_full_disk
		: > "$WORK/disk-full"
		restore_run full quiet full
		copied="$(cat "$WORK/disk-full")"
		rm "$WORK/disk-full" "$WORK/bin/cat" "$WORK/bin/cp"
		for window in $windows; do assert_started_once "$label" "full_$window"; done
		[ "$windows" != 1 ] || assert_survives full "$label: the old pane is unchanged"
		if [ -n "$copied" ]; then
			assert_says full full "$label: the session is reported"
			assert_eq "$(state_of full)" unfinished "$label: the state is unfinished"
		else
			# A text can also get its place without a copy, for example by a move.
			for window in $windows; do
				poll_until 5 shows_text "$window" && _ok "$label: no copy, text $window" || _ko "$label: no copy, text $window"
			done
		fi
		poll_until 5 _no_text_files
		assert_eq "$(find "$DIR" -name 'pane-*' | wc -l | tr -d ' ')" 0 "$label: no file with text is left"
		end_case "$label"
	done
}

# --- a window that the user zooms ---
_zoomed() { tmuxp display-message -p -t zoom:0 '#{window_zoomed_flag} #{pane_id}'; }
window_zoomed() {
	local label="the user zooms a window before a pane is added to it" zoomed number
	tmuxp new-session -d -s zoom -x 80 -y 40
	tmuxp split-window -d -t zoom:0
	begin_snapshot zoom
	add_window 0 saved 1 '*'
	for number in 0 1 2; do add_pane 0 "$number" "" "" "$((number == 0))"; done
	end_snapshot
	si_hold split zoom before 'tmux *split-window*'
	start_restore_run zoom quiet zoom
	if held_at split; then
		tmuxp resize-pane -Z -t zoom:0.1
		zoomed="$(_zoomed)"
		assert_contains "$zoomed" "1 %" "setup: the window is zoomed"
		si_go split
	fi
	finish_run zoom
	assert_eq "$(live_panes zoom | wc -l | tr -d ' ')" 3 "$label: the pane is added"
	assert_eq "$(_zoomed)" "$zoomed" "$label: it stays zoomed"
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases program_in_new_pane program_while_typing id_on_another_server restored_again old_pane_goes_away disk_full window_zoomed
restore_teardown
finish
