#!/usr/bin/env bash
# The file name of a running program can hold a newline or a tab. Its session is saved like
# any other: nothing of the name becomes a line or a field of the snapshot.

source "$(dirname "$0")/helpers/test_helpers.sh"

new_test_folder BIN_DIR
setup
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g default-shell /bin/sh
tmuxp set -g automatic-rename off
tmuxp set -g status off   # or some versions make the panes a line less high
socket="$(tmuxp display-message -p '#{socket_path}')"
file="$BIN_DIR/followed"
: > "$file"

layout() { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
runs() { [ "$(tmuxp display-message -p -t "$1" '#{pane_current_command}')" = "$2" ]; }
waits() { [ "$(tmuxp display-message -p -t "$1" '#{history_size}')" = 1 ] && ! runs "$1" sh && ! runs "$1" bash; }

# The program is a copy of tmux, because a copy of a program of macOS is not allowed to run.
# As a client that waits for an event of the test server it does nothing. It takes the place
# of the pane's shell, after a text that leaves one line in the history.
check_name() { # label file-name
	local label="a program with $1 in its name" id pid name
	cp "$TEST_TMUX" "$BIN_DIR/$2"
	tmuxp new-session -d -s odd -n first -x 80 -y 24 -c "$BIN_DIR" -e "ODD=$BIN_DIR/$2" -e "SOCKET=$socket" \
		'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23; do echo; done; echo ODD_TEXT; exec "$ODD" -S "$SOCKET" wait-for persist-test-never'
	poll_until 10 waits odd:0.0 || _ko "setup: the program does not run, $(tmuxp display-message -p -t odd:0.0 '#{pane_current_command} #{history_size}')"
	pid="$(tmuxp display-message -p -t odd:0.0 '#{pane_pid}')"
	name="$(tmuxp display-message -p -t odd:0.0 '#{pane_current_command}')"
	tmuxp new-window -d -t odd:1 -n second
	tmuxp send-keys -t odd:1 "tail -f $file" Enter
	poll_until 10 runs odd:1 tail || _ko "setup: tail does not run"

	tmuxp run-shell "$PLUGIN_DIR/scripts/save.sh quiet odd 2> '$BIN_DIR/said'"
	assert_eq "$(cat "$BIN_DIR/said")" "" "$label: the save reports no failure"
	assert_eq "$(layout odd | awk -F'\t' '{ print $1, $2, $3, NF }')" "$(printf '%s\n' 'pane odd 0 11' 'pane odd 1 11' 'window odd 0 8' 'window odd 1 8')" \
		"$label: the snapshot has the lines of its panes and windows, and no others"
	assert_eq "$(layout odd | awk -F'\t' '$1 == "pane" && $3 == 0 { print $8, $9 }')" ":$(cd "$BIN_DIR" && pwd -P) 1" "$label: its folder is saved"
	assert_eq "$(layout odd | awk -F'\t' -v pid="$pid" '$1 == "pane" && $3 == 0 && $10 == pid { print "the number of its process" }')" "" "$label: no other value is saved as its name"
	[[ "$2" == *[$'\n\t']* ]] || assert_eq "$(layout odd | awk -F'\t' '$1 == "pane" && $3 == 0 { print $10 }')" "$name" "$label: its name is saved"
	assert_eq "$(layout odd | awk -F'\t' '$1 == "pane" && $3 == 0 { print $11 }')" ":" "$label: no command of another process is saved for it"
	assert_eq "$(layout odd | awk -F'\t' '$1 == "pane" && $3 == 1 { print $11 }')" ":tail -f $file" "$label: the program of another pane is saved"

	tmuxp kill-session -t odd
	restore odd
	poll_until 10 runs odd:1 tail
	assert_eq "$(tmuxp list-panes -s -t odd -F '#{window_index}.#{pane_index} #{window_name} #{pane_current_path}' 2>/dev/null | head -1)" "0.0 first $(cd "$BIN_DIR" && pwd -P)" "$label: its pane is restored"
	assert_contains "$(pane_text odd:0.0)" "ODD_TEXT" "$label: its text is restored"
	assert_eq "$(tmuxp display-message -p -t odd:1 '#{pane_current_command}')" tail "$label: the program of another pane is restored"
	tmuxp kill-session -t odd
	rm -f "$TEST_PERSIST_DIR"/odd_* "$BIN_DIR/$2"
}
check_name "nothing special" program
check_name "a space" "pro gram"
check_name "a newline" $'pro\ngram'
# The rest of the name looks like the start of a line of the snapshot.
check_name "a newline and the word pane" $'pro\npane'
check_name "a tab" $'pro\tgram'

teardown
remove_test_folder "$BIN_DIR"
finish
