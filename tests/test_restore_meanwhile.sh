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
	hold_typing typing used 1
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

# The same while the layout is prepared: a file can't be created, or not be written. The
# snapshot itself is good.
write_full_awk() {
	cat > "$WORK/bin/awk" <<EOF
#!/bin/bash
[ -e "$WORK/disk-full" ] && [ -f /dev/fd/1 ] || exec "$(type -P awk)" "\$@"
echo awk >> "$WORK/disk-full"
"$(type -P awk)" "\$@" | /usr/bin/head -n 1
echo "awk: No space left on device" >&2
exit 2
EOF
	chmod +x "$WORK/bin/awk"
}
disk_full_at_layout() {
	local label how found last failed ways="unpack create write"
	[ "$(id -u)" != 0 ] || ways="unpack write"   # root can write everywhere
	# The work folder takes no new file once the snapshot is in it.
	printf '/bin/chmod 500 "${!#}" && echo mv >> %q\n' "$WORK/disk-full" > "$WORK/lock-folder"
	for how in $ways; do for found in none unset unfinished; do
		label="the disk is full before the restore can start ($how), session: $found"
		two_window_snapshot full
		last="$(last_of full)"
		if [ "$found" != none ]; then
			new_idle full
			note_pane full "$pane"
			[ "$found" = unset ] || set_state full "$found"
		fi
		: > "$WORK/disk-full"
		case "$how" in
			unpack) si_fail full 'tar *unpacked*' fail; echo tar > "$WORK/disk-full" ;;
			create) si_act full after 'mv */unpacked/*' "$WORK/lock-folder" ;;
			write) write_full_awk ;;
		esac
		restore_run full quiet full
		failed="$(cat "$WORK/disk-full")"
		rm -f "$WORK/disk-full" "$WORK/bin/awk"
		find "$DIR" -type d -name '.restore.*' -exec chmod 700 {} +
		if [ -z "$failed" ]; then
			# Nothing of the layout was written to the disk.
			assert_two_programs "$label"
		else
			assert_says full "'full' was not restored" "$label: the session is reported"
			assert_says_nothing_of full damaged "$label: the snapshot is not called damaged"
			if [ "$found" = none ]; then
				assert_only_sessions "$label"
			else
				assert_survives full "$label: the pane is unchanged"
				assert_eq "$(state_of full)" unfinished "$label: the state is unfinished"
				si_clock epoch +120
				run save "$SAVE" quiet full
				assert_eq "$(last_of full)" "$last" "$label: an automatic save leaves the latest snapshot"
			fi
		fi
		end_case "$label"
	done; done
}
assert_two_programs() { assert_started_once "$1" full_0 full_1; } # label

# --- windows that the user moves ---
# What a restore sets in the windows that it creates.
window_properties() { # window id
	tmuxp list-windows -t moved: -F '#{window_id} #{window_name} #{window_layout} #{window_zoomed_flag}' | grep "^$1 "
	tmuxp show-window-options -v -t "$1" automatic-rename
}
windows_moved() {
	local label how window mine created before
	for how in swapped moved; do
		label="the user's window is $how during the restore"
		new_idle moved
		tmuxp split-window -d -h -t moved:0
		tmuxp rename-window -t moved:0 mine
		tmuxp set-window-option -t moved:0 automatic-rename off
		begin_snapshot moved
		for window in 0 1 2; do
			add_window "$window" "saved$window" "$((window == 0))" '' even-vertical :
			add_pane "$window" 0 "" "" 1
		done
		end_snapshot
		mine="$(tmuxp display-message -p -t moved:0 '#{window_id}')"
		si_hold first moved after 'tmux *new-window*'
		start_restore_run moved quiet moved
		if held_at first; then
			created="$(tmuxp display-message -p -t moved:1 '#{window_id}')"
			if [ "$how" = swapped ]; then
				tmuxp swap-window -d -s moved:0 -t moved:1
			else
				tmuxp move-window -d -s moved:1 -t moved:7
				tmuxp move-window -d -s moved:0 -t moved:1
			fi
			before="$(window_properties "$mine")"
			si_go first
		fi
		finish_run moved
		assert_eq "$(tmuxp display-message -p -t "$mine" '#{window_index}')" 1 "setup: $how"
		assert_eq "$(window_properties "$mine")" "$before" "$label: its name, layout and options stay"
		assert_eq "$(tmuxp display-message -p -t "$created" '#{window_name}')" saved1 "$label: the restored window has its saved name"
		end_case "$label"
	done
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
run_cases program_in_new_pane program_while_typing id_on_another_server restored_again old_pane_goes_away disk_full disk_full_at_layout \
	windows_moved swapped_by_hook window_zoomed
restore_teardown
finish
