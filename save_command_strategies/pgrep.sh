#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

PANE_PID="$1"

exit_safely_if_empty_ppid() {
	if [ -z "$PANE_PID" ]; then
		exit 0
	fi
}

full_command() {
	# Only the first process is saved, and not if it has a newline, which pgrep
	# prints as it is. The delimiter, printed between processes, tells them apart.
	# Without "-d" (BusyBox) a pane is only saved if it runs a single process.
	local delimiter="|$$-$RANDOM$RANDOM|"
	# On Linux "-l" only prints the name of the process.
	local list="-lf"
	[ "$(uname)" != "Linux" ] || list="-af"
	{ \pgrep "$list" -d "$delimiter" -P "$PANE_PID" 2>/dev/null || \pgrep -lf -P "$PANE_PID"; } |
		LC_ALL=C awk -v delimiter="$delimiter" '
			NR > 1 { command = ""; exit }
			{
				command = $0
				sub(/^[^ ]* /, "", command)
				end = index(command, delimiter)
				if (end) { command = substr(command, 1, end - 1); exit }
			}
			END { print command }
		'
}

main() {
	exit_safely_if_empty_ppid
	full_command
}
main
