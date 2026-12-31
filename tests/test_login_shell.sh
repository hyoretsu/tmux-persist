#!/usr/bin/env bash
# Restored panes run "cat <file>; exec <shell>" through the user's default-shell.
# bash and zsh must come back as login shells, so their login files are sourced.
# Other shells must get no flag: "exec -l" is an error in dash, ksh, tcsh and
# fish, which would kill every restored pane. (tmux-resurrect#497)

source "$(dirname "$0")/helpers/test_helpers.sh"
setup

# Empty startup files, so the user's own ones (or zsh's first-run wizard) can't
# interfere with the shells under test.
mkdir "$TEST_PERSIST_DIR/home"
touch "$TEST_PERSIST_DIR/home/.zshrc"
tmuxp set-environment -g HOME "$TEST_PERSIST_DIR/home"
tmuxp set-environment -gr ZDOTDIR

pane_shows() { pane_text "$1" | \grep -q "^$2"; }
pane_started() { pane_text "$1" | \grep -q .; }

# Types a command until its output shows up: a shell may drop input that arrives
# while it is still starting.
pane_answers() { # session command output
	tmuxp send-keys -t "$1" "$2" Enter 2>/dev/null
	pane_shows "$1" "$3"
}

# Saves a session with the given global default-shell and restores its contents,
# optionally into a session that has its own default-shell.
restore_with_shell() { # session shell-path [session-shell-path]
	tmuxp set -g default-shell "$2"
	tmuxp new-session -d -s "$1"
	# Typed once, at the prompt: save drops a repeated command and output as if
	# it were a stack of prompts.
	poll_until 10 pane_started "$1"
	tmuxp send-keys -t "$1" "echo SAVED''_MARK" Enter
	poll_until 10 pane_shows "$1" SAVED_MARK
	save "$1"
	tmuxp kill-session -t "$1"
	tmuxp new-session -d -s "$1"
	[ -z "$3" ] || tmuxp set -t "$1" default-shell "$3"
	restore "$1"
}

start_command() { tmuxp display-message -p -t "$1" '#{pane_start_command}' 2>&1; }

# On failure, prints the pane so a CI log shows what happened in it.
check_pane() { # session description condition...
	local session="$1" description="$2"; shift 2
	"$@" && _ok "$description" && return
	_ko "$description"
	echo "    start command: $(start_command "$session")"
	pane_text "$session" | sed '/^$/d; s/^/    | /' | uniq
}

restored_through_exec() { start_command "$1" | \grep -q "; exec "; }

# The markers are typed with quotes inside, so only real output matches them.
# The saved text itself is not checked: a slow-starting shell can lose it, as
# restore deletes the file without waiting for the pane to read it.
assert_pane_survives() { # session
	poll_until 10 pane_answers "$1" "echo ALI''VE" ALIVE
	check_pane "$1" "$1: pane was restored through exec" restored_through_exec "$1"
	check_pane "$1" "$1: restored pane runs a live shell" pane_shows "$1" ALIVE
}

assert_login_shell() { # session login-test
	poll_until 10 pane_answers "$1" "$2 && echo LOG''IN" LOGIN
	check_pane "$1" "$1: restored pane is a login shell" pane_shows "$1" LOGIN
}

restore_with_shell bash "$(command -v bash)"
assert_pane_survives bash
assert_login_shell bash "shopt -q login_shell"

if command -v zsh >/dev/null 2>&1; then
	restore_with_shell zsh "$(command -v zsh)"
	assert_pane_survives zsh
	assert_login_shell zsh "[[ -o login ]]"
else
	echo "  skip - zsh is not installed"
fi

others=0
for shell in dash ksh tcsh fish; do
	command -v "$shell" >/dev/null 2>&1 || continue
	others=$((others + 1))
	restore_with_shell "$shell" "$(command -v "$shell")"
	assert_pane_survives "$shell"
	# tmux runs the pane's command with the session's own default-shell, if set.
	if [ "$others" -eq 1 ]; then
		restore_with_shell own-shell "$(command -v bash)" "$(command -v "$shell")"
		assert_pane_survives own-shell
	fi
done
[ "$others" -gt 0 ] || echo "  skip - no shell other than bash and zsh is installed"

teardown
finish
