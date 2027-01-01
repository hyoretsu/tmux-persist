#!/usr/bin/env bash
# A restore adds what is missing, and changes nothing else. Every saved program and text
# comes back once, in the pane it belongs to, also if a pane cannot be created.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- a used session gets what is missing, and nothing else changes ---
_window_line() { tmuxp list-windows -t "$1:" -F '#{window_index} #{window_name} #{window_active} #{window_zoomed_flag}' | sed -n "$(($2 + 1))p"; } # session window
_places() { tmuxp list-panes -t "$1" -F '#{pane_id} #{pane_left} #{pane_top} #{pane_width} #{pane_height}'; } # window
_titles() { tmuxp list-panes -s -t "$1:" -F '#{pane_id} #{pane_title}'; } # session
# One of the old places is unchanged. The other one is divided once, at any line, into
# its old pane and the new one.
split_fault() { # old places, new places
	BEFORE="$1" awk 'BEGIN {
			n = split(ENVIRON["BEFORE"], lines, "\n")
			for (i = 1; i <= n; i++) { split(lines[i], f, " "); was[f[1]] = f[2] " " f[3] " " f[4] " " f[5] }
		}
		{ now[$1] = $2 " " $3 " " $4 " " $5; count++; if (!($1 in was)) { new = $1; news++ } }
		END {
			if (count != 3 || news != 1) { print "panes: " count ", new: " news; exit }
			for (id in was) if (now[id] == was[id]) same++; else old = id
			if (same != 1) { print same + 0 " of 2 old panes are unchanged"; exit }
			split(was[old], w, " "); split(now[old], a, " "); split(now[new], b, " ")
			if (a[1] == w[1] && b[1] == w[1] && a[3] == w[3] && b[3] == w[3]) k = 2
			else if (a[2] == w[2] && b[2] == w[2] && a[4] == w[4] && b[4] == w[4]) k = 1
			else { print "not inside the old place: " now[old] " and " now[new]; exit }
			first = a[k] < b[k] ? a[k] : b[k]; high = a[k] < b[k] ? a[k + 2] : b[k + 2]
			second = a[k] < b[k] ? b[k] : a[k]; low = a[k] < b[k] ? b[k + 2] : a[k + 2]
			difference = high - low; if (difference < 0) difference = -difference
			if (first != w[k] || second != first + high + 1 || high + low + 1 != w[k + 2]) print "does not fill the old place"
			else if (difference > 1) print "sizes " high " and " low
		}' <<< "$2"
}
completes_used_session() {
	local label="a used session" panes p0 p1 window0 window1 titles places0 places1
	tmuxp new-session -d -s used -n mine0 -x 80 -y 40
	tmuxp split-window -d -t used:0
	tmuxp new-window -d -t used:1 -n mine1
	tmuxp split-window -d -h -t used:1
	tmuxp set-window-option -t used:0 automatic-rename off
	tmuxp set-window-option -t used:1 automatic-rename off
	panes=($(live_panes used))
	for p0 in "${panes[@]}"; do wait_prompt "$p0"; tmuxp select-pane -t "$p0" -T "title $p0"; done
	tmuxp select-window -t used:1
	tmuxp select-window -t used:0
	tmuxp resize-pane -Z -t "${panes[1]}"
	for p0 in 0 1 2 3; do note_pane "used$p0" "${panes[$p0]}"; done
	assert_ne "$(_places used:1 | awk '{ print $4 }' | sort -u | head -1)" 80 "$label: its panes lie side by side, the saved ones do not"

	begin_snapshot used
	add_window 0 saved0 0 '' "$(layout_text '80x40,0,0[80x10,0,0,1,80x29,0,11,2]')" ''
	add_window 1 saved1 0 '-' "$(layout_text '80x40,0,0[80x30,0,0,3,80x5,0,31,4,80x3,0,37,5]')" ''
	add_window 2 saved2 1 '*' "$(layout_text '80x40,0,0[80x12,0,0,6,80x27,0,13,7]')" off
	add_pane 0 0 "" "" 1
	add_pane 0 1 ""
	add_pane 1 0 "prog saved_used_1_0" "" 1
	add_pane 1 1 ""
	add_pane 1 2 "prog saved_used_1_2"
	add_pane 2 0 "prog saved_used_2_0"
	add_pane 2 1 "" "" 1 "new title"
	end_snapshot
	window0="$(_window_line used 0)" window1="$(_window_line used 1)" titles="$(_titles used)"
	places0="$(tmuxp display-message -p -t used:0 '#{window_layout}')" places1="$(_places used:1)"
	assert_eq "$window0" "0 mine0 1 1" "$label: window 0 is active and zoomed"

	restore_run used quiet used
	assert_started_once "$label" saved_used_1_2 saved_used_2_0
	assert_started saved_used_1_0 0 "$label: nothing is started for an old pane"
	assert_eq "$(_window_line used 0)" "$window0" "$label: name, zoom and focus of window 0"
	assert_eq "$(_window_line used 1)" "$window1" "$label: name of window 1"
	assert_eq "$(tmuxp display-message -p -t used:0 '#{window_layout}')" "$places0" "$label: layout of window 0"
	assert_eq "$(tmuxp show-window-options -v -t used:0 automatic-rename)$(tmuxp show-window-options -v -t used:1 automatic-rename)" "offoff" "$label: automatic-rename"
	assert_eq "$(split_fault "$places1" "$(_places used:1)")" "" "$label: window 1 is divided once"
	assert_eq "$(_titles used | grep -xF "$titles")" "$titles" "$label: titles of the old panes"
	for p1 in 0 1 2 3; do assert_survives_resized "used$p1" "$label: pane $p1 is kept"; done
	assert_eq "$(_window_line used 2)" "2 saved2 0 0" "$label: the new window has its saved name"
	assert_eq "$(_places used:2 | cut -d' ' -f2- | tr '\n' '|')" "0 0 80 12|0 13 80 27|" "$label: the new window has its saved layout"
	assert_eq "$(pane_value "$(tmuxp list-panes -t used:2 -F '#{pane_id}' | tail -1)" '#{pane_title}')" "new title" "$label: a new pane has its saved title"
	end_case "$label"
}

# The new pane must fit into one of the old ones, without moving the other.
completes_stacked_panes() {
	local label="a used session, panes one above the other" panes places
	tmuxp new-session -d -s used -x 80 -y 40
	tmuxp split-window -d -t used:0
	panes=($(live_panes used))
	wait_prompt "${panes[0]}"
	wait_prompt "${panes[1]}"
	run_program "${panes[0]}" live
	begin_snapshot used
	add_window 0 saved0 1 '*' "$(layout_text '80x40,0,0[80x30,0,0,3,80x5,0,31,4,80x3,0,37,5]')"
	add_pane 0 0 "" "" 1
	add_pane 0 1 ""
	add_pane 0 2 "prog third"
	end_snapshot
	places="$(_places used:0)"
	restore_run used quiet used
	assert_started_once "$label" third
	assert_eq "$(split_fault "$places" "$(_places used:0)")" "" "$label: the window is divided once"
	assert_eq "$(lines_read_by live)" 0 "$label: nothing is typed into the program"
	end_case "$label"
}

# --- saved text, with shells that start late ---
TEXT_PANES="0.0 0.1 1.0 1.1 2.0 2.1"
text_shown() { # sets $shown to the number of panes with exactly their own text
	local session place target
	shown=0
	for session in text1 text2 text3; do
		for place in $TEXT_PANES; do
			target="$(tmuxp list-panes -s -t "$session:" -F '#{window_index}.#{pane_index} #{pane_id}' | sed -n "s/^$place //p")"
			[ -n "$target" ] && [ "$(screen "$target" | grep -o 'OWN_[a-z0-9_.]*')" = "OWN_${session}_$place" ] && shown=$((shown + 1))
		done
	done
}
all_text_shown() { text_shown; [ "$shown" = 18 ]; }
text_snapshots() {
	local session place
	for session in text1 text2 text3; do
		begin_snapshot "$session"
		for place in 0 1 2; do add_window "$place" "w$place" "$((place == 0))" "$([ "$place" = 0 ] && echo '*')"; done
		for place in $TEXT_PANES; do add_pane "${place%.*}" "${place#*.}" "" "OWN_${session}_$place" "$((1 - ${place#*.}))"; done
		end_snapshot
	done
}
_no_text_files() { [ -z "$(find "$DIR" -name 'pane-*' 2>/dev/null)" ]; }
saved_text_comes_back() {
	local label
	cat > "$WORK/bin/lateshell" <<EOF
#!/bin/bash
for ((i = 0; i < 600; i++)); do [ -e "$WORK/start_shells" ] && break; /bin/sleep 0.05; done
exec /bin/bash "\$@"
EOF
	chmod +x "$WORK/bin/lateshell"
	tmuxp set -g default-shell "$WORK/bin/lateshell"
	for label in "shells that start after the restore" "shells that start at once"; do
		text_snapshots
		restore_run text quiet all
		: > "$WORK/start_shells"
		poll_until 15 all_text_shown
		assert_eq "$shown" 18 "$label: panes with their own text"
		poll_until 10 _no_text_files
		assert_eq "$(find "$DIR" -name 'pane-*' | wc -l | tr -d ' ')" 0 "$label: no file with text is left"
		end_case "$label"
	done
	tmuxp set -g default-shell /bin/bash
}

# --- a pane that disappears during the restore ---
retry_starts_all_programs() {
	local label="a pane is lost once"
	three_pane_snapshot retry saved
	set_sabotage_hook retry once "$WORK/sabotaged"
	restore_run retry quiet all
	clear_sabotage_hook
	assert_file "$WORK/sabotaged" "$label: it was lost"
	assert_three_panes retry saved "$label"
	end_case "$label"

	label="a pane is lost once, with a used pane"
	new_idle retry
	run_program "$pane" live
	note_pane retry "$pane" "$job"
	three_pane_snapshot retry saved
	rm "$WORK/sabotaged"
	set_sabotage_hook retry once "$WORK/sabotaged"
	restore_run retry quiet all
	clear_sabotage_hook
	assert_file "$WORK/sabotaged" "$label: it was lost"
	assert_started_once "$label" saved_0_1 saved_1_0
	assert_started saved_0_0 0 "$label: nothing is started for the used pane"
	assert_survives_resized retry "$label: the used pane is kept"
	assert_eq "$(lines_read_by live)" 0 "$label: nothing is typed into it"
	end_case "$label"
}

# --- panes with similar names and numbers ---
similar_names() {
	local label="similar names" number
	new_idle as
	run_program "$pane" live_as
	note_pane as "$pane" "$job"
	tmuxp new-session -d -s t -x 80 -y 60
	tmuxp move-window -s t:0 -t t:11
	pane="$(live_panes t)"
	wait_prompt "$pane"
	run_program "$pane" live_t
	note_pane t "$pane" "$job"
	lone_snapshot as s
	begin_snapshot t
	add_window 1 one 1 '*' tiled
	add_window 11 eleven
	for number in 0 1 2 3 4 5 6 7 8 9 10; do
		case "$number" in
			0|1|10) add_pane 1 "$number" "prog saved_t_1_$number" "" "$((number == 10))" ;;
			*) add_pane 1 "$number" "" ;;
		esac
	done
	add_pane 11 0 "prog saved_t_11_0" "" 1
	end_snapshot
	restore_run similar quiet all
	assert_started_once "$label" saved_s saved_t_1_0 saved_t_1_1 saved_t_1_10
	assert_survives as "$label: as is kept"
	assert_survives t "$label: the used pane of t is kept"
	assert_eq "$(lines_read_by live_as)$(lines_read_by live_t)$(starts_of saved_as)$(starts_of saved_t_11_0)" 0000 "$label: nothing is started in a used pane"
	end_case "$label"
}

# --- panes that cannot be created ---
missing_panes() {
	local label started rows
	for label in "a pane fails, new session" "a pane fails, used session"; do
		begin_snapshot fails
		add_window 0 first 1 '*'
		add_window 1 second
		add_pane 0 0 "prog saved_0_0" "" 1
		add_pane 1 0 "prog saved_1_0" "" 1
		add_pane 1 1 "prog saved_1_1"
		end_snapshot
		if [ "$label" = "a pane fails, used session" ]; then
			new_idle fails
			tmuxp move-window -s fails:0 -t fails:4
			run_program "$pane" live
			note_pane fails "$pane" "$job"
		fi
		si_fail fails 'tmux *split-window*' fail
		started="$(date +%s)"
		restore_run fails quiet fails
		assert_started_once "$label" saved_0_0 saved_1_0
		assert_started saved_1_1 0 "$label: the program of the missing pane is not started"
		assert_says fails "fails" "$label: the session is reported"
		if [ "$label" = "a pane fails, used session" ]; then
			assert_done_since "$started" fails "$label"
			assert_survives fails "$label: the used pane is kept"
		else
			assert_eq "$(state_of fails)" unfinished "$label: the state is unfinished"
		fi
		end_case "$label"
	done

	label="no pane can be created"
	new_idle none
	note_pane none "$pane"
	lone_snapshot none
	si_fail none 'tmux *split-window*' fail
	si_fail none 'tmux *new-window*' fail
	restore_run none quiet none
	assert_survives none "$label: the pane is kept"
	assert_started saved_none 0 "$label: nothing is started"
	assert_says none none "$label: the session is reported"
	end_case "$label"

	label="a window that is too small"
	# 24 lines have room for 12 panes one above the other.
	begin_snapshot small
	add_window 0 first 1 '*'
	add_window 1 second
	for ((rows = 0; rows < 14; rows++)); do add_pane 0 "$rows" "" "" "$((rows == 0))"; done
	add_pane 1 0 "prog saved_1_0" "" 1
	end_snapshot
	restore_run small quiet small
	assert_started_once "$label" saved_1_0
	# A restore that changes the layout in between could make them all fit.
	if [ "$(live_panes small | wc -l | tr -d ' ')" = 15 ]; then
		assert_contains "$(state_of small)" "done-" "$label: all panes fit, the state is done"
	else
		assert_says small "small" "$label: the session is reported"
		assert_eq "$(state_of small)" unfinished "$label: the state is unfinished"
	fi
	end_case "$label"
}

restore_setup
run_cases completes_used_session completes_stacked_panes saved_text_comes_back retry_starts_all_programs \
	similar_names missing_panes
restore_teardown
finish
