#!/usr/bin/env bash
# What a save keeps of the text of real panes: below a real prompt, below a program that
# runs, and over several save and restore cycles. The rule itself is in test_capture.sh.
# Rows marked (guard) also pass without the fix.

source "$(dirname "$0")/helpers/test_helpers.sh"

export BASH_SILENCE_DEPRECATION_WARNING=1
setup
tmuxp set -g @persist-save-command-strategy pgrep
new_test_folder SHELL_DIR

# Starts session "w" with a shell that has the given prompt, and waits for the prompt.
bash_with() { # PS1
	printf "PS1='%s'\n" "$1" > "$SHELL_DIR/rc"
	use_shell "env BASH_SILENCE_DEPRECATION_WARNING=1 bash --noprofile --rcfile '$SHELL_DIR/rc'"
}
use_shell() { # command
	tmuxp set -g default-command "$1"
	tmuxp kill-session -t w 2>/dev/null
	tmuxp new-session -d -s w -x 80 -y 24
	poll_until 10 at_prompt
}
screen() { echo "$(tmuxp capture-pane -p -S - -t w: 2>/dev/null | sed 's/ *$//')"; }
at_prompt() { case "$(screen | tail -1)" in '$'|'%'|'❯') ;; *) return 1 ;; esac; }
shows() { screen | \grep -qxF -e "$1"; }
shows_at_prompt() { shows "$1" && at_prompt; }

run() { # command line-to-wait-for
	tmuxp send-keys -t w: -l "$1"
	tmuxp send-keys -t w: Enter
	poll_until 10 shows_at_prompt "$2"
}
# For a program that goes on, the line to wait for is at the bottom.
start() { # command last-line
	tmuxp send-keys -t w: -l "$1"
	tmuxp send-keys -t w: Enter
	poll_until 10 last_line_is "$2"
}
last_line_is() { [ "$(screen | tail -1)" = "$1" ]; }

saved() {
	save w
	echo "$(tar xzOf "$TEST_PERSIST_DIR/w_last" ./pane_contents/pane-w:0.0 2>/dev/null |
		LC_ALL=C sed "s/$(printf '\033')\[[0-9;?]*[ -\/]*[@-~]//g; s/ *\$//")"
}
cycle() {
	save w
	tmuxp kill-session -t w
	tmuxp new-session -d -s w -x 80 -y 24
	restore w
	poll_until 10 shows_at_prompt MARK_ONE
}
count() { screen | \grep -c -e "$1"; }

# --- one save ---
if command -v zsh >/dev/null 2>&1; then
	mkdir "$SHELL_DIR/zsh"
	echo "PS1='%% '" > "$SHELL_DIR/zsh/.zshrc"
	use_shell "env ZDOTDIR='$SHELL_DIR/zsh' zsh -d"
	run 'echo MARK_ONE' MARK_ONE
	assert_eq "$(saved | \grep .)" $'% echo MARK_ONE\nMARK_ONE' "zsh, one command: command and output are saved"
fi
bash_with '\n$ '
run 'echo MARK_ONE' MARK_ONE
assert_eq "$(saved | \grep .)" $'$ echo MARK_ONE\nMARK_ONE' "blank line and prompt, one command: both are saved (guard)"
bash_with '$ '
run 'seq 3' 3
assert_eq "$(saved)" $'$ seq 3\n1\n2\n3' "bash, seq 3: all numbers are saved"
bash_with '\w\n❯ '
run 'cd /; echo MARK_ONE' MARK_ONE
assert_eq "$(saved | tail -3)" $'❯ cd /; echo MARK_ONE\nMARK_ONE\n/' "prompt without ASCII letters: only its last line goes"

# --- no prompt at the bottom ---
bash_with '$ '
start "printf '%s\n' one two; exec sleep 300" two
assert_eq "$(saved | tail -2)" $'one\ntwo' "a program runs: its last line is saved"
bash_with '$ '
start "bash -c 'printf \"%s\n\" one two; read -r answer; exit'" two
assert_eq "$(saved | tail -2)" $'one\ntwo' "a script of a shell runs: its last line is saved"
bash_with '$ '
start "printf '%s\n' one; printf 50%%; exec sleep 300" '50%'
assert_eq "$(saved | tail -2)" $'one\n50%' "a program runs: its last line is saved, without a newline"
bash_with '$ '
run 'echo MARK_ONE' MARK_ONE
tmuxp set -w -t w: remain-on-exit on
tmuxp send-keys -t w: C-d
pane_is_dead() { [ "$(tmuxp display-message -p -t w: '#{pane_dead}')" = 1 ]; }
poll_until 10 pane_is_dead
assert_contains "$(saved)" $'$ echo MARK_ONE\nMARK_ONE\n$' "the shell has exited: everything is saved (guard)"

# --- cycles ---
bash_with '$ '
run 'echo MARK_ONE' MARK_ONE
for i in 1 2 3; do cycle; done
assert_eq "$(screen | \grep .)" $'$ echo MARK_ONE\nMARK_ONE\n$' "3 cycles, one-line prompt: nothing is added or lost (guard)"

# \t is the time, so the upper lines differ
bash_with '\n[\t] work\n$ '
run 'echo MARK_ONE' MARK_ONE
cycle
once="$(count '^\[.*\] work$')"
[ "$once" -le 3 ] && within=yes || within="no: $once"
assert_eq "$within" yes "1 cycle, two-line prompt: at most one upper line more (guard)"
for i in 1 2 3; do cycle; done
assert_eq "$(count '^\[.*\] work$')" "$once" "4 cycles, two-line prompt: no more upper lines than after the first (guard)"
assert_eq "$(screen | sed 's/^\[.*\]/[]/' | \grep . | head -3)" $'[] work\n$ echo MARK_ONE\nMARK_ONE' \
	"4 cycles, two-line prompt: command and output stay (guard)"
# other window sizes move the saved text
tmuxp resize-window -t w: -x 50 -y 10
tmuxp resize-window -t w: -x 80 -y 24
cycle
assert_eq "$(count '^\[.*\] work$')" "$once" "a cycle after other window sizes: no more upper lines (guard)"

run 'echo MARK_ONE' MARK_ONE
run 'echo MARK_TWO' MARK_TWO
cycle
cycle
assert_eq "$(count '^MARK_ONE$') $(count '^MARK_TWO$')" "2 1" "work after a restore, 2 more cycles: all output stays (guard)"

teardown
remove_test_folder "$SHELL_DIR"
finish
