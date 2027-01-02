#!/usr/bin/env bash
# How a saved command gets into a restored pane: into that pane only, in full, and without
# a trace in the user's paste buffers.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- synchronize-panes ---
synchronized_live_window() {
	local label="a live window with synchronize-panes" id
	new_idle sync
	run_program "$pane" live
	note_pane live "$pane" "$job"
	id="$(tmuxp split-window -d -h -P -F '#{pane_id}' -t "$pane")"
	wait_prompt "$id"
	tmuxp send-keys -t "$id" -l "prog unsent "
	_shows_unsent() { [ "$(screen "$id" | tail -1)" = "RDYprog unsent" ]; }
	poll_until 10 _shows_unsent || _ko "setup: text without Enter"
	note_pane unsent "$id"
	tmuxp set-window-option -t sync:0 synchronize-panes on
	begin_snapshot sync
	add_window 0 saved 1 '*'
	add_pane 0 0 "" "" 1
	add_pane 0 1
	add_pane 0 2 "prog sync_2"
	add_pane 0 3 "prog sync_3"
	end_snapshot
	restore_run sync quiet sync
	assert_started_once "$label" sync_2 sync_3
	assert_eq "$(lines_read_by live)" 0 "$label: the running program reads nothing"
	assert_started unsent 0 "$label: text without Enter does not run"
	assert_survives_resized live "$label: the program's pane is unchanged"
	assert_survives_resized unsent "$label: the pane with the text is unchanged"
	assert_eq "$(tmuxp show-window-options -v -t sync:0 synchronize-panes)" on "$label: it stays on"
	end_case "$label"
}

synchronized_everywhere() {
	local label="synchronize-panes for all windows"
	tmuxp set-window-option -g synchronize-panes on
	three_pane_snapshot sync saved
	restore_run sync quiet sync
	assert_three_panes sync saved "$label"
	assert_eq "$(tmuxp show-window-options -gv synchronize-panes)" on "$label: it stays on"
	tmuxp set-window-option -gu synchronize-panes
	end_case "$label"
}

# --- length ---
repeated() { # text length
	local text=""
	while [ "${#text}" -lt "$2" ]; do text="$text$1"; done
	printf '%s' "${text:0:$2}"
}
length_and_sum() { printf '%s' "${#1} "; printf '%s' "$1" | cksum; } # text
_args_arrived() { [ -s "$WORK/args" ]; }
long_commands() {
	local label saved
	printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" > '$WORK/args.new'" "mv '$WORK/args.new' '$WORK/args'" > "$WORK/bin/args"
	chmod +x "$WORK/bin/args"
	tmuxp set -g @persist-processes "prog args"
	# Until bash reads its first line, the terminal keeps only the start of a long one.
	echo "read -t 2 <> '$WORK/nothing'" > "$WORK/slow.bashrc"
	for label in "2000 characters full of quotes" "12000 ordinary characters" "12000 characters, and the shell still starts"; do
		case "$label" in
			2000*) saved="$(repeated "it''s \"'a'\" " 1999)x" ;;
			12000*) saved="$(repeated "please read this text " 11999)x" ;;
		esac
		begin_snapshot long
		add_window 0 saved 1 '*'
		add_pane 0 0 "args $saved" "" 1
		end_snapshot
		[[ "$label" != *starts ]] ||
			tmuxp set -g default-command "env PS1=RDY HISTFILE= /bin/bash --noprofile --rcfile '$WORK/slow.bashrc'"
		rm -f "$WORK/args"
		restore_run long quiet long
		poll_until 10 _args_arrived
		assert_eq "$(length_and_sum "$(cat "$WORK/args" 2>/dev/null)")" "$(length_and_sum "$saved")" "$label: the command arrives in full"
		assert_eq "$(run_errors long)" "" "$label: nothing is reported"
		end_case "$label"
	done
	tmuxp set -g @persist-processes prog
}

# --- shells without a line editor ---
# The terminal itself collects the line there, and drops what is over its limit.
case "$(uname)" in Linux) LINE_LIMIT=4095 ;; *) LINE_LIMIT=1023 ;; esac   # bytes, without the line end
type_through_buffer() { # pane text
	printf '%s\r' "$2" | tmuxp load-buffer -b typed -
	tmuxp paste-buffer -d -r -b typed -t "$1"
}
_line_arrived() { [ -s "$WORK/line" ]; }
# What a terminal gives to "head" when a line of this length is typed.
typed_line() { # length
	local text="$(repeated x "$1")"
	rm -f "$WORK/line"
	new_idle limit
	type_line "$pane" "head -n 1 > $WORK/line"
	_runs_head() { [ "$(pane_value "$pane" '#{pane_current_command}')" = head ]; }
	poll_until 10 _runs_head || _ko "setup: head does not run"
	type_through_buffer "$pane" "$text"
	poll_until 2 _line_arrived
	[ "$(cat "$WORK/line")" = "$text" ] && echo "in full" || echo "not in full"
	tmuxp kill-session -t limit
}
_lines_arrived() { [ "$(cat "$WORK/lines" 2>/dev/null | wc -l)" -ge "$1" ]; } # number
without_line_editor() {
	local label shell how text first second
	assert_eq "$(typed_line "$LINE_LIMIT")" "in full" "a line of $LINE_LIMIT bytes arrives in a terminal"
	assert_eq "$(typed_line $((LINE_LIMIT + 1)))" "not in full" "a line of $((LINE_LIMIT + 1)) bytes does not"
	printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" >> '$WORK/lines'" > "$WORK/bin/lines"
	chmod +x "$WORK/bin/lines"
	first="lines first $(repeated "some text " $((LINE_LIMIT * 2 / 3)))x"
	second="lines second $(repeated "more text " $((LINE_LIMIT * 2 / 3)))x"
	for shell in "/bin/dash" "/bin/bash --norc --noprofile --noediting"; do
		[ -x "${shell%% *}" ] || continue
		for how in "at the limit" "over the limit" "several lines"; do
			label="${shell%% *} without a line editor, $how"
			tmuxp set -g default-command "env PS1=RDY HISTFILE= $shell"
			tmuxp set -g @persist-processes "prog lines"
			case "$how" in
				"at the limit") text="lines $(repeated "some text " $((LINE_LIMIT - 7)))x" ;;
				"over the limit") text="lines $(repeated "some text " $((LINE_LIMIT - 6)))x" ;;
				"several lines")
					text="many"
					# Each line has the arrow, because the setting is read line by line.
					tmuxp set -g @persist-processes "\$'many->$first\\n->$second'" ;;
			esac
			rm -f "$WORK/lines"
			begin_snapshot lines
			add_window 0 saved 1 '*'
			add_pane 0 0 "$text" "" 1
			end_snapshot
			restore_run lines quiet lines
			case "$how" in
				"at the limit")
					poll_until 10 _lines_arrived 1
					assert_eq "$(length_and_sum "$(cat "$WORK/lines" 2>/dev/null)")" "$(length_and_sum "${text#lines }")" "$label: the command arrives in full"
					assert_eq "$(run_errors lines)" "" "$label: nothing is reported" ;;
				"over the limit")
					wait_prompt "$(live_panes lines)"
					assert_eq "$(screen "$(live_panes lines)")" RDY "$label: nothing is typed"
					assert_eq "$(cat "$WORK/lines" 2>/dev/null)" "" "$label: nothing is started"
					assert_says lines "too long" "$label: the message says why" ;;
				"several lines")
					poll_until 10 _lines_arrived 2
					text="${first#lines }"$'\n'"${second#lines }"
					assert_eq "$(length_and_sum "$(cat "$WORK/lines" 2>/dev/null)")" "$(length_and_sum "$text")" "$label: each arrives in full"
					assert_eq "$(run_errors lines)" "" "$label: nothing is reported" ;;
			esac
			end_case "$label"
		done
	done
	tmuxp set -g @persist-processes prog
}

# --- two entries of the user's list for one program ---
# The bash of Debian and Ubuntu reads /etc/bash.bashrc before the file of --rcfile, and that
# sets a prompt of its own. So the prompt is set here, at the end: it shows that bash has
# started. What was typed before that is above it on the screen.
write_starting_rc() {
	printf '%s\n' "read -t 5 <> '$WORK/nothing'" "PS1=RDY" > "$WORK/starting.bashrc"
}
# Both commands are typed at once, so the second waits in the terminal while the first one
# runs. The terminal keeps only its limit, also while a shell with a line editor still starts.
# So nothing is typed there if all lines together are longer, and the message names the program.
several_entries() {
	local label how length arguments
	printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" >> '$WORK/entries'" > "$WORK/bin/entry"
	chmod +x "$WORK/bin/entry"
	write_starting_rc
	tmuxp set -g @persist-processes '"tool->entry first *" "tool->entry second *"'
	for how in "short" "each line under the limit" "each line under the limit, and the shell still starts" "each line over the limit"; do
		label="two entries for one program, $how"
		case "$how" in
			short) length=20 ;;
			*under*) length=$((LINE_LIMIT * 2 / 3)) ;;
			*) length=$((LINE_LIMIT * 3 / 2)) ;;
		esac
		arguments="$(repeated "some text " "$length")x"
		[[ "$how" != *starts ]] ||
			tmuxp set -g default-command "env PS1=RDY HISTFILE= /bin/bash --noprofile --rcfile '$WORK/starting.bashrc'"
		rm -f "$WORK/entries"
		begin_snapshot entries
		add_window 0 saved 1 '*'
		add_pane 0 0 "tool $arguments" "" 1
		end_snapshot
		restore_run entries quiet entries
		pane="$(live_panes entries)"
		if [ "$how" = short ]; then
			_both_ran() { [ "$(grep -c . "$WORK/entries" 2>/dev/null)" = 2 ]; }
			poll_until 10 _both_ran
			assert_eq "$(cat "$WORK/entries" 2>/dev/null)" "first $arguments"$'\n'"second $arguments" "$label: both run with all of them"
			assert_eq "$(run_errors entries)" "" "$label: nothing is reported"
		else
			# If something was typed, the prompt can show a part of it, or still be to come.
			poll_until 10 at_prompt "$pane"
			assert_eq "$(screen "$pane" | cut -c1-60)" RDY "$label: nothing is typed"
			assert_eq "$(cut -c1-60 "$WORK/entries" 2>/dev/null)" "" "$label: nothing is started"
			assert_says entries "too long" "$label: the message says why"
			assert_says entries "tool some text" "$label: the message names the program"
			assert_says_nothing_of entries "no line editor" "$label: the message does not say that bash has no line editor"
		fi
		end_case "$label"
	done
	tmuxp set -g @persist-processes prog
}

# Only after a wait is it known that a shell has no line editor, and a startup restore has no
# time for one wait per session. So no more than one of them may ask its pane again before the
# next session begins. Each pane is at its prompt when it is asked first. This counts calls
# and no seconds, because a slow machine takes longer for everything.
# The shells of the last two sessions start slowly, and need their own time.
sessions_share_the_wait() {
	local label="several sessions, no line editor" session arguments asked
	[ -x /bin/dash ] || return 0
	mkdir "$WORK/plain" "$WORK/starting" "$WORK/late"
	cat > "$WORK/bin/shell_of_folder" <<-EOF
		#!/bin/bash
		export PS1=RDY HISTFILE=
		case "\$PWD" in
			*/starting) exec /bin/bash --noprofile --rcfile '$WORK/starting.bashrc' ;;
			*/late) exec perl -e 'select undef, undef, undef, 4; exec "/bin/dash"' ;;
			*) exec /bin/dash ;;
		esac
	EOF
	cat > "$WORK/wait_ready" <<-EOF
		[[ "\$*" =~ %[0-9]+ ]] || exit
		pane="\$BASH_REMATCH"
		case "\$("\$SI_REAL_tmux" display-message -p -t "\$pane" '#{pane_current_path}')" in */plain) ;; *) exit 0 ;; esac
		for ((i = 0; i < 400; i++)); do
			[[ "\$("\$SI_REAL_tmux" capture-pane -p -t "\$pane")" != *RDY* ]] || exit 0
			/bin/sleep 0.05
		done
		exit 1
	EOF
	printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" >> '$WORK/entries'" > "$WORK/bin/entry"
	chmod +x "$WORK/bin/entry" "$WORK/bin/shell_of_folder"
	write_starting_rc
	rm -f "$WORK/entries"
	tmuxp set -g default-command "$WORK/bin/shell_of_folder"
	tmuxp set -g @persist-processes 'prog "tool->entry first *" "tool->entry second *"'
	arguments="$(repeated "some text " $((LINE_LIMIT * 2 / 3)))"
	for session in s1_plain s2_plain s3_plain s4_starting s5_late; do
		begin_snapshot "$session"
		add_window 0 saved 1 '*'
		case "$session" in
			*late) pane_directory="$WORK/late" add_pane 0 0 "prog $session" "" 1 ;;
			*) pane_directory="$WORK/${session#*_}" add_pane 0 0 "tool $session $arguments$session" "" 1 ;;
		esac
		end_snapshot
	done
	si_act all before 'tmux *#{pane_tty}*#{pane_in_mode}*' "$WORK/wait_ready"
	SI_CAP=20000 restore_run all quiet all
	_plain_ended() { [ "$(grep -c '_plain$' "$WORK/entries" 2>/dev/null)" = 6 ]; }
	poll_until 10 _plain_ended
	for session in s1_plain s2_plain s3_plain; do
		assert_eq "$(length_and_sum "$(grep " $session " "$WORK/entries")")" \
			"$(length_and_sum "first $session $arguments$session"$'\n'"second $session $arguments$session")" "$label: both lines of $session arrive in full"
		assert_says_nothing_of all "$session" "$label: nothing is reported about $session"
	done
	asked="$(si_log all | awk '/new-session/ { n++ } /#{pane_tty}.*#{pane_in_mode}/ { asked[n]++ }
		END { for (i = 1; i <= 3; i++) { if (!asked[i]) never++; if (asked[i] > 1) again++ } print never + 0, again + 0 }')"
	assert_eq "${asked% *}" 0 "setup: each session's pane is asked for its shell"
	[ "${asked#* }" -le 1 ] && _ok "$label: they share one wait" ||
		_ko "$label: they share one wait (got ${asked#* } sessions of 3 that wait)"

	label="the same, and the shell of a later session still starts"
	pane="$(live_panes s4_starting)"
	poll_until 10 at_prompt "$pane"
	assert_eq "$(screen "$pane" | cut -c1-60)" RDY "$label: nothing is typed"
	assert_says all "tool s4_starting" "$label: the message names the program"
	label="the same, and a later session's pane is ready only after some seconds"
	assert_started_once "$label" s5_late
	assert_says_nothing_of all s5_late "$label: nothing is reported"
	tmuxp set -g @persist-processes prog
	end_case "several sessions, no line editor"
}

# --- the user's paste buffers ---
buffers() {
	tmuxp list-buffers -F '#{buffer_name} #{buffer_size}' | while read -r name size; do
		echo "$name $size $(tmuxp show-buffer -b "$name")"
	done
}
# With this limit, one more unnamed buffer removes the oldest.
buffers_stay() {
	local label how before
	tmuxp set -g buffer-limit 2
	tmuxp set-buffer oldest
	tmuxp set-buffer -b mine named
	tmuxp set-buffer newest
	before="$(buffers)"
	assert_eq "$(echo "$before" | wc -l | tr -d ' ')" 3 "setup: three buffers"
	for how in "the command is typed" "the pane is used right before" "the restore is killed"; do
		label="paste buffers, $how"
		lone_snapshot buffers
		case "$how" in
			"the command is typed")
				restore_run buffers quiet buffers
				assert_started_once "$label" saved_buffers ;;
			"the pane is used right before")
				hold_typing typing buffers 1
				start_restore_run buffers quiet buffers
				if held_at typing; then
					pane="$(live_panes buffers)"
					# tmux shows a script under the name of its shell, so not "prog".
					run_cat "$pane"
					note_pane live "$pane" "$job"
					si_go typing
				fi
				finish_run buffers
				assert_survives live "$label: nothing is typed"
				assert_started saved_buffers 0 "$label: the saved program is not started" ;;
			"the restore is killed")
				si_hold typing buffers after "$FILLING"
				start_restore_run buffers quiet buffers
				if held_at typing; then
					kill_run buffers
					si_go typing
				fi
				finish_children buffers ;;
		esac
		assert_eq "$(buffers)" "$before" "$label: the same buffers in the same order"
		end_case "$label"
	done
	tmuxp list-buffers -F '#{buffer_name}' | while read -r name; do tmuxp delete-buffer -b "$name"; done
	tmuxp set -gu buffer-limit
}

restore_setup
mkfifo "$WORK/nothing"   # nothing is ever written to it
assert_ps_works
run_cases synchronized_live_window synchronized_everywhere long_commands without_line_editor \
	several_entries sessions_share_the_wait buffers_stay
restore_teardown
finish
