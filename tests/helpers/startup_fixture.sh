#!/usr/bin/env bash
#
# Servers on a socket called "default" for the startup restore, and a time limit that ends
# when a test says so. Source this after restore_fixture.sh, whose start_server it replaces.
#
# Nothing here can reach the user's own server: the sockets are given by path, in the test
# folder, and the stand-in for tmux refuses every other one.

STARTUP_SOCKET=""
OPTION=@persist-startup-restore
MARKER=@persist-startup
# A call about the marker, and not about the option, whose name begins the same.
CLAIM='tmux *if-shell*@persist-startup[!-]*'
LATE_TEXT="next server start"

startup_setup() {
	trap_stops restore_cleanup
	restore_setup
}

# On $STARTUP_SOCKET, or <work folder>/s/default. $SERVER_CONFIG is its config file.
start_server() {
	if [ ! -e "$WORK/s" ]; then
		mkdir "$WORK/s" || stop_file "cannot make $WORK/s"
		write_sleep "$WORK/bin/sleep"
	fi
	TEST_SERVER=(-S "${STARTUP_SOCKET:-$WORK/s/default}")
	_start_server_on "${TEST_SERVER[@]}"
}
# With -L, tmux makes the socket in $TMUX_TMPDIR. Without that folder it would use /tmp.
start_named_server() { # name
	[ "$TMUX_TMPDIR" = "$WORK/t" ] && [ -d "$WORK/t" ] || stop_file "TMUX_TMPDIR is not in the test folder"
	TEST_SERVER=(-L "$1")
	_start_server_on -L "$1"
}
_start_server_on() { # -S|-L socket
	si_server "$1" "$2" -f "${SERVER_CONFIG:-/dev/null}" new-session -d -s _bootstrap -x 80 -y 24 "exec sleep 900"
	tmuxp set -g @persist-dir "$DIR"
	tmuxp set -g default-shell /bin/bash
	tmuxp set -g default-command "$SHELL_COMMAND"
	tmuxp set -g automatic-rename off
	tmuxp set -g message-limit 10000
	[ -n "$SERVER_CONFIG" ] || default_options | while read -r option value; do tmuxp set -g "$option" "$value"; done
	tmuxp run-shell "echo \$TMUX > '$WORK/tmux'"
	PLUGIN_TMUX="$(cat "$WORK/tmux")"
	SERVER_PID="${PLUGIN_TMUX%,*}"
	SERVER_PID="${SERVER_PID##*,}"
	check_server
}
default_options() {
	echo "@persist-save-on-exit off"
	echo "@persist-auto-restore off"
	echo "@persist-processes prog"
	/bin/ps -p $$ >/dev/null 2>&1 || echo "@persist-save-command-strategy pgrep"
}
check_server() {
	case "$PLUGIN_TMUX" in "$WORK"/*,[0-9]*) ;; *) stop_file "not the test server: '$PLUGIN_TMUX'" ;; esac
}

# A server whose config loads the plugin, as at a real start. The first command waits for it.
start_with_plugin() { # [config line...]
	SERVER_CONFIG="$WORK/tmux.conf"
	{
		echo "set -g @persist-dir '$DIR'"
		echo "set -g default-shell /bin/bash"
		echo "set -g default-command '$SHELL_COMMAND'"
		default_options | sed 's/^/set -g /'
		[ "$#" -eq 0 ] || printf '%s\n' "$@"
		echo "run-shell \"'$PLUGIN_DIR/persist.tmux'\""   # quoted for tmux, and for its shell
	} > "$SERVER_CONFIG"
	start_server
	SERVER_CONFIG=""
}

# The plugin's time limit is one "sleep" of 30 to 199 s. It is logged in $WORK/limits, and
# ends at its time or as soon as $WORK/limit is there. The short ones of the process whose
# number is in $WORK/fast end at once, and are counted in $WORK/polls.
write_sleep() { # file
	cat > "$1" <<EOF
#!/bin/bash
case "\$*" in
	0.*)
		[ -e "$WORK/fast" ] && [ "\$(cat "$WORK/fast")" = "\$PPID" ] || exec "$(type -P sleep)" "\$@"
		echo >> "$WORK/polls"
		exit ;;
	[3-9][0-9]|1[0-9][0-9]) echo "\$1 \$\$" >> "$WORK/limits" ;;
	*) exec "$(type -P sleep)" "\$@" ;;
esac
exec perl -e 'for (1 .. 20 * \$ARGV[1]) { last if -e \$ARGV[0]; select undef, undef, undef, 0.05 }
	open F, ">>", \$ARGV[2]; print F "over\n"' "$WORK/limit" "\$1" "$WORK/limits.over"
EOF
	chmod +x "$1"
}
limit_started() { [ -s "$WORK/limits" ]; }
end_limit() { : > "$WORK/limit"; }
# One sleep that leaves time for the start of the load, and it does not go on.
assert_limit() { # label
	local seconds="$(awk '{ print $1 }' "$WORK/limits" 2>/dev/null | tr '\n' ' ')" _ pid left=""
	case "$seconds" in
		[45][0-9]" ") _ok "$1: the load is limited by one sleep of 40 to 59 s" ;;
		*) _ko "$1: the load is limited by one sleep of 40 to 59 s (got '$seconds')" ;;
	esac
	while read -r _ pid; do
		poll_until 2 _ended "$pid" || left="$left $pid"
	done 2>/dev/null < "$WORK/limits"
	[ -n "$seconds" ] && [ -z "$left" ] && _ok "$1: the sleep does not go on" || _ko "$1: the sleep does not go on"
}
assert_within_limit() { assert_no_file "$WORK/limits.over" "$1: the load ends before its limit"; } # label
# tmux shows what a load prints to the user.
assert_prints_nothing() { # label [run]
	assert_eq "$(run_output "${2:-load}")$(run_errors "${2:-load}")" "" "$1: the load prints nothing"
}

# A new case on a new server, with the option on unless it says otherwise.
new_server() { # [value]
	end_server
	remove_case_files
	start_server
	tmuxp set -g "$OPTION" "${1-on}"
}
remove_case_files() {
	local name
	check_folders
	si_reset
	si_ps terminal
	empty_persist_dir
	for name in limit limits limits.over restoring open fast polls; do rm -f "$WORK/$name"; done
	: > "$WORK/starts"
	: > "$WORK/reads"
}
end_startup_case() { # label
	si_check "$1"
}

# "1" while the startup restore runs, "done" after it.
marker() { tmuxp show-options -gqv "$MARKER"; }
start_time() { tmuxp display-message -p '#{start_time}'; }
# Counts the sessions that restores begin with.
count_restores() { tmuxp set -g @persist-hook-pre-restore-all "echo x >> '$WORK/restoring'"; }
restores_begun() { [ ! -e "$WORK/restoring" ] && echo 0 || grep -c . "$WORK/restoring"; }
assert_not_restored() { # label [live session...]
	assert_only_sessions "$@"
	assert_eq "$(marker)" "" "$1: $MARKER is not set"
	assert_eq "$(grep -c . "$WORK/starts")" 0 "$1: no program is started"
}
# Each was restored by lone_snapshot's snapshot, and nothing else was.
assert_restored() { # label session...
	local label="$1" session programs=(); shift
	assert_only_sessions "$label" "$@"
	for session in "$@"; do programs+=("saved_$session"); done
	assert_started_once "$label" "${programs[@]}"
}
# Automatic saves skip a session whose restore is still due, and store every other one.
assert_saves() { # label session
	local last="$(last_of "$2")"
	next_second
	run save "$SAVE" quiet all
	assert_ne "$(last_of "$2")" "$last" "$1: an automatic save stores $2"
}
assert_skips() { # label session
	local last="$(last_of "$2")"
	next_second
	run save "$SAVE" quiet all
	assert_eq "$(last_of "$2")" "$last" "$1: an automatic save skips $2"
}
late_messages() { run_messages "$1" | grep -c "$LATE_TEXT"; } # run

# Runs the load in a process group of its own, so that it can be killed as a whole.
start_group() { set -m; start_run "$@"; set +m; } # run command...
kill_group() { # pid of a job of this shell [signal]
	jobs -rp | grep -qx "$1" || { _ko "setup: $1 is not a running job"; return; }
	kill "-${2:-KILL}" -- "-$1"
}
