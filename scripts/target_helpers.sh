# Loaded before helpers.sh, which already calls tmux while it is loaded.

# Without "-u", and without a UTF-8 locale or $TMUX, tmux prints "_" for every tab and
# every letter like "é".
tmux() {
	command tmux -u "$@"
}

# Prints the id ("$12") of the session with exactly this name, as tmux reports it.
# Every other call targets the session by "<id>:": as a target, a name can also mean a
# window, a pane, or a session whose name only starts like it.
session_id_by_name() {
	local line id
	while IFS= read -r line; do
		id="${line%% *}"
		if [ "${line#* }" = "$1" ] && [ "$(session_name_by_id "$id")" = "$1" ]; then
			echo "$id"
			return
		fi
	done < <(tmux list-sessions -F "#{session_id} #{session_name}" 2>/dev/null)
	return 1
}

# Prints the name of the session with this id. Fails if the session is gone.
# (display-message does not fail then.)
session_name_by_id() {
	local names
	names="$(tmux list-windows -t "$1:" -F "#{session_name}" 2>/dev/null)" || return 1
	printf '%s\n' "${names%%$'\n'*}"
}

# Stands for the ";" between two commands in the functions below.
THEN=$'\034'

# Prints a command, or several, in the syntax that tmux parses.
tmux_command() { # argument...
	# A line break must not be quoted as it is: tmux drops spaces and "#..." after it.
	local quote="'" escaped="'\\''" line_break="'\"\\n\"'" argument
	for argument in "$@"; do
		if [ "$argument" = "$THEN" ]; then
			printf ' ;'
		elif [[ "$argument" =~ ^[A-Za-z-]+$ ]]; then
			printf ' %s' "$argument"
		else
			argument="${argument//$quote/$escaped}"
			printf " '%s'" "${argument//$'\n'/$line_break}"
		fi
	done
}

# Runs a tmux command, but only on the server $SERVER_PID, if that is set: another one can
# use the same ids. It never starts a server. The exit status does not tell whether the
# command ran.
on_server() { # argument...
	local pid="#{pid}"
	tmux if-shell -F "#{==:#{pid},${SERVER_PID-$pid}}" "$(tmux_command "$@")"
}
