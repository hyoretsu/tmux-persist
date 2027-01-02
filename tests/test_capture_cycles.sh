#!/usr/bin/env bash
# What a save keeps of the text of real panes: below a real prompt, below a program that
# runs, and over several save and restore cycles. The rule itself is in test_capture.sh.
# Rows marked (guard) also pass without the fix.

source "$(dirname "$0")/helpers/test_helpers.sh"

export BASH_SILENCE_DEPRECATION_WARNING=1
setup
tmuxp set -g @persist-save-command-strategy pgrep
# Every save writes a snapshot then, so one that was skipped shows.
tmuxp set -g @persist-skip-unchanged off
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
	remember_save
}
screen() { echo "$(tmuxp capture-pane -p -S - -t w: 2>/dev/null | sed 's/ *$//')"; }
at_prompt() { case "$(screen | tail -1)" in '$'|'%'|'❯'|'% '*:[0-9][0-9]) ;; *) return 1 ;; esac; }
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

# No row may pass because nothing was saved: the text of a save counts only if there is
# another snapshot than at the last remember_save.
last_save() { readlink "$TEST_PERSIST_DIR/w_last"; }
remember_save() { LAST_SAVE="$(last_save)"; }
is_saved() { [ "$(last_save)" != "$LAST_SAVE" ]; }

saved() {
	remember_save
	save w
	is_saved || { echo "(not saved)"; return; }
	echo "$(tar xzOf "$TEST_PERSIST_DIR/w_last" ./pane_contents/pane-w:0.0 2>/dev/null |
		LC_ALL=C sed "s/$(printf '\033')\[[0-9;?]*[ -\/]*[@-~]//g; s/ *\$//")"
}
save_and_kill() {
	remember_save
	save w
	is_saved || _ko "the save of a cycle was skipped"
	tmuxp kill-session -t w
}
# Automatic saves skip a session for a minute after its restore. This moves the end of the
# restore back by that minute.
restore_a_minute_ago() {
	local state
	restore w
	poll_until 10 restore_is_done || _ko "the restore of a cycle is done (state: $(session_state_of_w))"
	state="$(session_state_of_w)"
	tmuxp set-option -t w: @persist-session "done-$((${state#done-} - 60))"
}
session_state_of_w() { tmuxp show-options -qv -t w: @persist-session 2>/dev/null; }
restore_is_done() { [[ "$(session_state_of_w)" =~ ^done-[0-9]+$ ]]; }
cycle() {
	save_and_kill
	restore_a_minute_ago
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
# "ok 1" is above "ok", like a command line above its bare prompt
bash_with '$ '
start "printf '%s\n' 'ok 1' ok; exec sleep 300" ok
assert_eq "$(saved | tail -2)" $'ok 1\nok' "a program runs, and its last line starts one above it: it is saved (guard)"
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

# --- a shell that saves while it closes, as in docs/auto_save_and_restore.md ---
#
# The cursor is on the empty row below the text then. Above it is the prompt where the
# shell was closed. bash adds "exit", or "logout" as a login shell, and zsh nothing.
# "set +m", because without it bash on macOS sometimes prints an error of its own there.
tmuxp set -g @persist-save-on-exit off
mkdir "$SHELL_DIR/home" "$SHELL_DIR/zsh-exit"
own_save="'$PLUGIN_DIR/scripts/save.sh' quiet -- w >/dev/null 2>&1"
closing_bash() { # PS1 [login]
	printf "PS1='%s'\nHISTFILE=\nclosing() { set +m; %s; }\ntrap closing EXIT\n" "$1" "$own_save" > "$SHELL_DIR/home/.bash_profile"
	local options="--noprofile --rcfile '$SHELL_DIR/home/.bash_profile'"
	[ "$2" != login ] || options=-l
	use_shell "env HOME='$SHELL_DIR/home' BASH_SILENCE_DEPRECATION_WARNING=1 bash $options"
}
closing_zsh() { # PS1 [RPS1 [command at the start]]
	printf "PS1=\$'%s'\nRPS1='%s'\nHISTFILE=\nzshexit() { %s; }\n%s\n" "$1" "$2" "$own_save" "$3" > "$SHELL_DIR/zsh-exit/.zshrc"
	use_shell "env ZDOTDIR='$SHELL_DIR/zsh-exit' zsh -d"
}
text_saved() { # without a clock on the right
	is_saved || { echo "(not saved)"; return; }
	echo "$(tar xzOf "$TEST_PERSIST_DIR/w_last" ./pane_contents/pane-w:0.0 2>/dev/null |
		LC_ALL=C sed "s/$(printf '\033')\[[0-9;?]*[ -\/]*[@-~]//g; s/ *\$//; s/ *[0-9:]\{7,8\}\$//" | \grep .)"
}
is_closed() { ! tmuxp has-session -t =w 2>/dev/null; }
close_shell() { # key...
	remember_save
	tmuxp send-keys -t w: "$@"
	poll_until 15 is_closed || _ko "the shell closes"
	is_saved || _ko "the save of a closing shell was skipped"
}
new_from_save() {
	restore_a_minute_ago
	poll_until 10 at_prompt
}
# The text after the first time must be exactly the given one, and never change.
closes_4_times() { # label text key...
	local label="$1" want="$2" i wrong=""; shift 2
	for i in 1 2 3 4; do
		[ "$i" = 1 ] || new_from_save
		close_shell "$@"
		[ "$(text_saved)" = "$want" ] || wrong="$wrong $i"
	done
	assert_eq "$wrong" "" "$label: closes that changed the text"
	[ -z "$wrong" ] || text_saved | sed 's/^/         /'
}
out=$'echo MARK_ONE\nMARK_ONE'
closing_bash '$ '
run 'echo MARK_ONE' MARK_ONE
closes_4_times "bash, Ctrl-d" "\$ $out" C-d
closing_bash '$ ' login
run 'echo MARK_ONE' MARK_ONE
closes_4_times "login bash, Ctrl-d" "\$ $out" C-d
closing_bash '$ '
run 'echo MARK_ONE' MARK_ONE
closes_4_times "bash, exit typed (guard)" "\$ $out" exit Enter
closing_bash 'work\n❯ '
run 'echo MARK_ONE' MARK_ONE
closes_4_times "bash, two-line prompt, Ctrl-d" $'work\n❯ '"$out"$'\nwork' C-d
if command -v zsh >/dev/null 2>&1; then
	closing_zsh '%% '
	run 'echo MARK_ONE' MARK_ONE
	closes_4_times "zsh, Ctrl-d" "% $out" C-d
	closing_zsh '%% ' '%*'
	run 'echo MARK_ONE' MARK_ONE
	closes_4_times "zsh, clock on the right, Ctrl-d" "% $out" C-d
	closing_zsh '%% '
	run 'echo MARK_ONE' MARK_ONE
	closes_4_times "zsh, exit typed" "% $out" exit Enter
	closing_zsh 'work\n❯ '
	run 'echo MARK_ONE' MARK_ONE
	closes_4_times "zsh, two-line prompt, Ctrl-d (guard)" $'work\n❯ '"$out"$'\nwork' C-d
fi

# What bash adds is on a line of its own or, as in bash 3.2, behind the prompt. So look at
# one that closes without a save.
printf "PS1='$ '\n" > "$SHELL_DIR/rc"
use_shell "env BASH_SILENCE_DEPRECATION_WARNING=1 bash --noprofile --rcfile '$SHELL_DIR/rc'; exec sleep 300"
tmuxp send-keys -t w: C-d
shows_exit() { [[ "$(screen | tail -1)" == *exit ]]; }
poll_until 10 shows_exit
case "$(screen)" in
	$'$\nexit') before_exit=$'\n' ;;
	'$ exit') before_exit=' ' ;;
	*) _ko "setup: what bash adds when it closes (got '$(screen)')" ;;
esac

# Nothing is run, so the first close can't know that the line above is a prompt. It keeps
# the prompt once, and after that nothing may come or go.
close_untouched_6_times() { # label text [idle: every second time a save from outside, then the end]
	local label="$1" want="$2" i counts="" wrong=""
	for i in 1 2 3 4 5 6; do
		[ "$i" = 1 ] || new_from_save
		if [ "$3" = idle ] && [ $((i % 2)) = 0 ]; then
			save_and_kill
		else
			close_shell C-d
		fi
		counts="$counts $(text_saved | \grep -c .)"
		[ "$(text_saved)" = "$want" ] || wrong="$wrong $i"
	done
	assert_eq "$wrong" "" "$label, nothing run: closes with another text than the prompt once (lines:$counts)"
	[ -z "$wrong" ] || text_saved | sed 's/^/         /'
}
closing_bash '$ '
close_untouched_6_times "bash" "\$${before_exit}exit"
closing_bash 'work\n❯ '
close_untouched_6_times "bash, two-line prompt" $'work\n❯'"${before_exit}exit"
closing_bash 'work\n❯ ' login
close_untouched_6_times "login bash, two-line prompt" $'work\n❯'"${before_exit}logout"
if command -v zsh >/dev/null 2>&1; then
	closing_zsh '%% '
	close_untouched_6_times "zsh" '%'
	closing_zsh 'work\n❯ '
	close_untouched_6_times "zsh, two-line prompt" $'work\n❯'
	closing_zsh 'work\n❯ '
	close_untouched_6_times "zsh, two-line prompt, every second time an idle save" $'work\n❯' idle
	# The prompt is the same as where the last shell was closed, but not all above it.
	echo 'news: first' > "$SHELL_DIR/news"
	closing_zsh 'work\n❯ ' '' "cat '$SHELL_DIR/news'"
	close_shell C-d
	echo 'news: second' > "$SHELL_DIR/news"
	new_from_save
	close_shell C-d
	assert_contains "$(text_saved)" 'news: first' "zsh, nothing run, another message at the next start: the first one stays (guard)"
	assert_contains "$(text_saved)" 'news: second' "zsh, nothing run, another message at the next start: it stays too (guard)"
fi
# ... and work after such closes stays
closing_bash 'work\n❯ '
close_shell C-d
new_from_save
close_shell C-d
new_from_save
run 'seq 3' 3
close_shell C-d
assert_contains "$(text_saved)" $'❯ seq 3\n1\n2\n3' "bash, two-line prompt, work after closes without any: it stays (guard)"

# The same picture without a shell that closes: everything is output.
bash_with '$ '
start "bash -c 'printf \"%s\n\" out exit; read -r answer; exit'" exit
assert_eq "$(saved | tail -2)" $'out\nexit' "a script of a shell prints exit: all output stays"
bash_with '$ '
tmuxp send-keys -t w: -l "echo out; echo exit; $own_save; echo saved"
tmuxp send-keys -t w: Enter
poll_until 15 shows_at_prompt saved
assert_eq "$(text_saved | tail -2)" $'out\nexit' "a save typed below output that ends with exit: all output stays"
bash_with '$ '
tmuxp send-keys -t w: -l "echo one; echo two; $own_save; echo saved"
tmuxp send-keys -t w: Enter
poll_until 15 shows_at_prompt saved
assert_eq "$(text_saved | tail -2)" $'one\ntwo' "a save typed below output: all output stays"
# The same lines with the cursor behind spaces: a shell that closes leaves it in column 0.
bash_with '$ '
tmuxp send-keys -t w: -l "printf '%s\n' 'ok 1' ok; printf '  '; $own_save; echo; echo saved"
tmuxp send-keys -t w: Enter
poll_until 15 shows_at_prompt saved
assert_eq "$(text_saved | tail -2)" $'ok 1\nok' "a save from inside, cursor not in column 0: all output stays (guard)"

teardown
remove_test_folder "$SHELL_DIR"
finish
