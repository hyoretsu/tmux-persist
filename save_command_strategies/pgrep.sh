#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

PANE_PID="$1"

exit_safely_if_empty_ppid() {
	if [ -z "$PANE_PID" ]; then
		exit 0
	fi
}

full_command() {
	# Arguments are printed as they are, newlines included. The delimiter tells
	# them from the end of the first process, which is the only one that is saved.
	local delimiter="|$$-$RANDOM$RANDOM|"
	local command="$(\pgrep -lf -d "$delimiter" -P "$PANE_PID")"
	command="${command%%"$delimiter"*}"
	case "$command" in
		*$'\n'*) ;; # can't be restored
		*) printf '%s\n' "${command#* }" ;;
	esac
}

main() {
	exit_safely_if_empty_ppid
	full_command
}
main
