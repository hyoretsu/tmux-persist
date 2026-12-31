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

# Types a command until its output shows up: a shell may drop input that arrives
# while it is still starting.
pane_answers() { # session command output
	tmuxp send-keys -t "$1" "$2" Enter 2>/dev/null
	pane_shows "$1" "$3"
}

# Saves a session running the given default-shell and restores its contents.
restore_with_shell() { # session shell-path
	tmuxp set -g default-shell "$2"
	tmuxp new-session -d -s "$1"
	poll_until 10 pane_answers "$1" "echo SAVED''_MARK" SAVED_MARK
	save "$1"
	tmuxp kill-session -t "$1"
	tmuxp new-session -d -s "$1"
	restore "$1"
}

# The markers are typed with quotes inside, so only real output matches them.
assert_pane_survives() { # session
	poll_until 10 pane_answers "$1" "echo ALI''VE" ALIVE
	assert_contains "$(pane_text "$1")" "SAVED_MARK" "$1: pane contents restored"
	pane_shows "$1" ALIVE && _ok "$1: restored pane runs a live shell" ||
		_ko "$1: restored pane runs a live shell"
}

assert_login_shell() { # session login-test
	poll_until 10 pane_answers "$1" "$2 && echo LOG''IN" LOGIN
	pane_shows "$1" LOGIN && _ok "$1: restored pane is a login shell" ||
		_ko "$1: restored pane is a login shell"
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
done
[ "$others" -gt 0 ] || echo "  skip - no shell other than bash and zsh is installed"

teardown
finish
