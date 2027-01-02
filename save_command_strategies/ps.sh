#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/../scripts/foreground_helpers.sh"

PANE_PID="$1"
PANE_TTY="$2"   # can be missing

exit_safely_if_empty_ppid() {
	if [ -z "$PANE_PID" ]; then
		exit 0
	fi
}

full_command() {
	local child
	child="$(foreground_child "$PANE_PID" "$PANE_TTY" "args")"
	if [ "$?" -ne 2 ]; then
		printf '%s\n' "${child#* }"
		return
	fi
	ps -ao "ppid,args" |
		sed "s/^ *//" |
		grep "^${PANE_PID} " |
		cut -d' ' -f2- |
		head -1 # the pane's shell may have other child processes
}

main() {
	exit_safely_if_empty_ppid
	full_command
}
main
