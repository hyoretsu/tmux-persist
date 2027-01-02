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
	# Only one process is saved, and not if it has a newline, which pgrep prints as it
	# is. The delimiter, printed between processes, tells them apart.
	# Without "-d" (BusyBox) a pane is only saved if it runs a single process.
	local delimiter="|$$-$RANDOM$RANDOM|"
	# On Linux "-l" only prints the name of the process.
	local list="-lf" processes child=""
	[ "$(uname)" != "Linux" ] || list="-af"
	# The "." keeps newlines at the end.
	processes="$(\pgrep "$list" -d "$delimiter" -P "$PANE_PID" 2>/dev/null || \pgrep -lf -P "$PANE_PID"; echo .)"
	# ps can be slow, so it is only asked if there is a choice. Without an answer, the first
	# process is saved.
	if [[ "$processes" == *"$delimiter"* ]]; then
		child="$(foreground_child "$PANE_PID" "$PANE_TTY")" && child="${child:-none}" || child=""
	fi
	printf '%s' "${processes%.}" |
		LC_ALL=C awk -v delimiter="$delimiter" -v child="$child" '
			# A process ends at a delimiter or at the end of the output.
			function end_process() {
				if (child == "" || pid == child) { print command; done = 1; exit }
				pid = ""
			}
			{
				rest = $0
				if (pid != "") command = ""   # it has a newline
				while (1) {
					end = index(rest, delimiter)
					text = end ? substr(rest, 1, end - 1) : rest
					if (pid == "") {
						pid = command = text
						sub(/ .*/, "", pid)
						sub(/^[^ ]* /, "", command)
					}
					if (!end) break
					end_process()
					rest = substr(rest, end + length(delimiter))
				}
			}
			END { if (!done && pid != "") end_process() }
		'
}

main() {
	exit_safely_if_empty_ppid
	full_command
}
main
