#!/usr/bin/env bash
# Some values of a pane can be empty: its title, and in newer versions of tmux the number
# of its process once that has ended. The values after an empty one keep their places in the
# snapshot, and a restore brings them back.

source "$(dirname "$0")/helpers/test_helpers.sh"

new_test_folder BIN_DIR
BIN_DIR="$(cd "$BIN_DIR" && pwd -P)"
mkdir "$BIN_DIR/one" "$BIN_DIR/two" || exit 1
for i in 1 2 3 4; do : > "$BIN_DIR/followed$i"; done
setup
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g default-shell /bin/sh
tmuxp set -g automatic-rename off
tmuxp set -g status off   # or some versions make the panes a line less high

layout() { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
saved() { layout "$1" | awk -F'\t' -v place="$2" '$1 == "pane" && $3 "." $6 == place { print "[" $7 "] " $8 " " $9 " " $11 }'; }
live() { tmuxp display-message -p -t "$1:$2" '[#{pane_title}] :#{pane_current_path} #{pane_active}' 2>/dev/null; }
runs() { [ "$(tmuxp display-message -p -t "$1" '#{pane_current_command}')" = "$2" ]; }
# The pane runs exactly this command line, as a child of its shell.
list="-lf"; [ "$(uname)" != Linux ] || list="-af"   # there "-l" only prints the name
runs_line() { pgrep "$list" -P "$(tmuxp display-message -p -t "$1" '#{pane_pid}')" 2>/dev/null | grep -qE "^[0-9]+ $2\$"; }
follow() { # pane file
	tmuxp send-keys -t "$1" "tail -f $2" Enter
	poll_until 10 runs "$1" tail || _ko "setup: tail does not run in $1"
}
save_quietly() { # session label
	tmuxp run-shell "$PLUGIN_DIR/scripts/save.sh quiet $1 2> '$BIN_DIR/said'"
	assert_eq "$(cat "$BIN_DIR/said")" "" "$2: the save reports no failure"
}

# --- empty titles ---
# In each window one pane has no title. In the first it is not the active one, in the second
# it is. A title can also begin with a colon, which marks other fields of the snapshot.
tmuxp new-session -d -s titles -n first -x 80 -y 40 -c "$BIN_DIR/one"
tmuxp split-window -d -t titles:0 -c "$BIN_DIR/two"
tmuxp new-window -d -t titles:1 -n second -c "$BIN_DIR/two"
tmuxp split-window -d -t titles:1 -c "$BIN_DIR/one"
tmuxp select-pane -t titles:0.0 -T ''
tmuxp select-pane -t titles:0.1 -T 'a title'
tmuxp select-pane -t titles:1.0 -T ''
tmuxp select-pane -t titles:1.1 -T ':colon'
tmuxp select-pane -t titles:0.1
tmuxp select-pane -t titles:1.0
i=0
for place in 0.0 0.1 1.0 1.1; do i=$((i + 1)); follow "titles:$place" "$BIN_DIR/followed$i"; done
PLACES=("no title, not active|0.0|[] :$BIN_DIR/one 0|1" "a title, active|0.1|[a title] :$BIN_DIR/two 1|2"
	"no title, active|1.0|[] :$BIN_DIR/two 1|3" "a title with a colon|1.1|[:colon] :$BIN_DIR/one 0|4")
for entry in "${PLACES[@]}"; do
	IFS='|' read -r label place want i <<< "$entry"
	assert_eq "$(live titles "$place")" "$want" "setup: $label"
done
save_quietly titles "empty titles"
for entry in "${PLACES[@]}"; do
	IFS='|' read -r label place want i <<< "$entry"
	assert_eq "$(saved titles "$place")" "$want :tail -f $BIN_DIR/followed$i" "$label: title, folder, active flag and program are saved"
done
tmuxp kill-session -t titles
restore titles
for entry in "${PLACES[@]}"; do
	IFS='|' read -r label place want i <<< "$entry"
	poll_until 10 runs_line "titles:$place" "tail -f $BIN_DIR/followed$i" && _ok "$label: the program is restored" ||
		_ko "$label: the program is restored (the pane runs '$(tmuxp display-message -p -t "titles:$place" '#{pane_current_command}' 2>/dev/null)')"
	assert_eq "$(live titles "$place")" "$want" "$label: title, folder and active flag are restored"
done
tmuxp kill-session -t titles

# --- a pane whose program has ended ---
# It stays open because of remain-on-exit. Its text leaves one line in the history, so that
# number would be taken for the one of a process.
dead() { [ "$(tmuxp display-message -p -t "$1" '#{pane_dead} #{history_size}')" = "1 1" ]; }
check_ended() { # label title
	tmuxp new-session -d -s ended -n first -x 80 -y 24 -c "$BIN_DIR/one"
	tmuxp set-option -w -t ended:0 remain-on-exit on
	tmuxp select-pane -t ended:0 -T "$2"
	tmuxp respawn-pane -k -t ended:0 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23; do echo; done; printf ENDED_TEXT'
	poll_until 10 dead ended:0 || _ko "setup: $1: $(tmuxp display-message -p -t ended:0 '#{pane_dead} #{history_size}')"
	tmuxp new-window -d -t ended:1 -n second -c "$BIN_DIR/two"
	follow ended:1 "$BIN_DIR/followed1"
	save_quietly ended "$1"
	assert_eq "$(layout ended | awk -F'\t' '$1 == "pane" && $3 == 0 { print "[" $7 "] " $9 }')" "[$2] 1" "$1: title and active flag are saved"
	assert_eq "$(layout ended | awk -F'\t' '$1 == "pane" && $3 == 0 { print $11 }')" ":" "$1: no command of another process is saved for it"
	assert_contains "$(saved ended 1.0)" ":$BIN_DIR/two 1 :tail -f $BIN_DIR/followed1" "$1: the other pane is saved"
	tmuxp kill-session -t ended
	restore ended
	assert_eq "$(tmuxp display-message -p -t ended:0 '#{window_name} [#{pane_title}]' 2>/dev/null)" "first [$2]" "$1: its pane is restored"
	assert_contains "$(pane_text ended:0)" "ENDED_TEXT" "$1: its text is restored"
	poll_until 10 runs_line ended:1 "tail -f $BIN_DIR/followed1" && _ok "$1: the program of the other pane is restored" || _ko "$1: the program of the other pane is restored"
	tmuxp kill-session -t ended
	rm -f "$TEST_PERSIST_DIR"/ended_*
}
check_ended "an ended program" "a title"
check_ended "an ended program, no title" ""

# --- snapshots from before ---
# Titles are as they were: empty, or with a colon that belongs to them. In the last window,
# the line is as earlier versions saved a pane without a title: each value after it is one
# place too far left. What it had is lost, but it must not take anything else along.
pane_line() { local IFS=$'\t'; printf '%s\n' "pane	before	$*"; }
mkdir "$BIN_DIR/made" || exit 1
{
	pane_line 0 1 ':*' 0 '' ":$BIN_DIR/one" 0 tail ":tail -f $BIN_DIR/followed1"
	pane_line 0 1 ':*' 1 'a title' ":$BIN_DIR/two" 1 tail ":tail -f $BIN_DIR/followed2"
	pane_line 1 0 ':-' 0 ':colon' ":$BIN_DIR/two" 1 tail ":tail -f $BIN_DIR/followed3"
	pane_line 2 0 ':' 0 ":$BIN_DIR/one" 1 tail 4242 ':'
	printf 'window\tbefore\t%s\t:%s\t%s\t:%s\ttiled\toff\n' 0 first 1 '*' 1 second 0 - 2 third 0 ''
} > "$BIN_DIR/made/layout"
tar czf "$TEST_PERSIST_DIR/before_20200101T000000.tgz" -C "$BIN_DIR/made" ./layout
ln -s before_20200101T000000.tgz "$TEST_PERSIST_DIR/before_last"
restore before
for entry in "no title|0.0|[] :$BIN_DIR/one 0|1" "a title|0.1|[a title] :$BIN_DIR/two 1|2" "a title with a colon|1.0|[:colon] :$BIN_DIR/two 1|3"; do
	IFS='|' read -r label place want i <<< "$entry"
	poll_until 10 runs_line "before:$place" "tail -f $BIN_DIR/followed$i" && _ok "an old snapshot, $label: the program is restored" || _ko "an old snapshot, $label: the program is restored"
	assert_eq "$(live before "$place")" "$want" "an old snapshot, $label: title, folder and active flag are restored"
done
assert_eq "$(tmuxp list-panes -s -t before -F '#{window_index}.#{pane_index} #{window_name}' 2>/dev/null | tr '\n' '|')" \
	"0.0 first|0.1 first|1.0 second|2.0 third|" "an old snapshot: all windows and panes are restored"

teardown
remove_test_folder "$BIN_DIR"
finish
