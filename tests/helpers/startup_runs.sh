#!/usr/bin/env bash
#
# Does starting tmux bring every saved session back once? (slice 4: S4.2 to S4.5, S4.8, X3)
# tests/test_startup_clients.sh runs the short form of this, or the long one.
#
# Each run starts a tmux server from nothing, with a config file that loads the plugin
# and turns @persist-startup-restore on, and then looks at what came back. The saved
# sessions come from a real save by the same plugin. Their programs are stand-ins that
# log every start and every line typed into them.
#
#   normal    the first client runs "attach -t =<session>"
#   kill0.5   the same, but the first client is killed 0.5 s after the start
#   kill2     the same, 2 s after the start
#   kill5     the same, 5 s after the start
#   later     like kill0.5, but the next client comes 70 s after the kill, when the first
#             server may have exited
#   clients   four clients run "new-session -A -s main"
#   slow      like normal, but the restore stops in its second session until the first
#             client's command has run, so it takes longer than the config may be held
#   gone      like slow, but then the server is ended. The restore goes on once the next
#             client has started a new server
#   hold      the plugin is held at the first line of helpers.sh, and the first
#             client is killed there
#
# <session> is the one that is restored last. In every run one more client ("the next
# client") runs "new-session -A -s next": 1 s after the kill, or once the restore is over.
# "next" is not a saved session, so that what the restore owes does not depend on when this
# client gets in.
#
# One more saved session, "old", has a snapshot that is 30 days old. It must not come back.
#
# The plugin limits its load with one "sleep 55". With --fast that sleep ends when a run
# has come far enough, so that no run takes a minute. If there is no such sleep, the runs
# take as long as the plugin does.
#
# Exit status: 0 all runs passed, 1 a run failed, 2 no answer (wrong usage, a broken
# fixture, a kill outside the config's load, or a computer that is too slow).
#
# No server but its own is ever contacted: every call names a socket in this script's
# own folder. Needs bash, perl, pgrep, script, tar, and ps, or lsof in a sandbox without ps.

set -u

usage() {
	cat <<'USAGE'
usage: startup_runs.sh [options]
  --plugin DIR       the plugin to load (default: the checkout this script is in)
  --versions "V..."  tmux versions (default: that of the tmux in PATH)
  --bin-dir DIR      where DIR/<version>/tmux is. A version that is not there is
                     taken from PATH, if the tmux there is exactly that version
  --runs "R..."      of: normal kill0.5 kill2 clients hold kill5 later slow
                     gone (default: all)
  --reps N           how often each of the first four runs. The others run once
                     (default: 3)
  --sessions N       saved sessions, 2 to 15. One has two programs, the others one
                     (default: 15)
  --fast             3 sessions, runs normal, clients, hold, slow and gone, once each, and
                     the limit of the load in no time. Options after it change that
  --keep             keep the folder with the logs
Lists can also be separated by commas.
Without --fast, all runs but normal and clients can take over a minute each: the design
lets the config wait for up to 60 s. Terminals: the sessions and up to 8 more.
USAGE
}

no_answer() { echo "startup_runs: $*" >&2; exit 2; }

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" || exit 2
VERSIONS="$(tmux -V 2>/dev/null)" BIN_DIR="" FAST="" RUNS="normal kill0.5 kill2 clients hold kill5 later slow gone" REPS=3 SESSIONS=15 KEEP=""
VERSIONS="${VERSIONS#tmux }"
while [ $# -gt 0 ]; do
	case "$1" in
		--fast) FAST=1 RUNS="normal clients hold slow gone" REPS=1 SESSIONS=3; shift; continue ;;
		--keep) KEEP=1; shift; continue ;;
		-h|--help) usage; exit 0 ;;
		--plugin|--versions|--bin-dir|--runs|--reps|--sessions) [ $# -ge 2 ] || { usage >&2; exit 2; } ;;
		*) usage >&2; exit 2 ;;
	esac
	case "$1" in
		--plugin) PLUGIN="$2" ;;
		--versions) VERSIONS="${2//,/ }" ;;
		--bin-dir) BIN_DIR="$2" ;;
		--runs) RUNS="${2//,/ }" ;;
		--reps) REPS="$2" ;;
		--sessions) SESSIONS="$2" ;;
	esac
	shift 2
done
case "$REPS" in [1-9]) ;; *) no_answer "--reps: 1 to 9" ;; esac
case "$SESSIONS" in [2-9]|1[0-5]) ;; *) no_answer "--sessions: 2 to 15" ;; esac
[ -n "$VERSIONS" ] && [ -n "$RUNS" ] || no_answer "nothing to run"
for run in $RUNS; do
	case "$run" in normal|kill0.5|kill2|clients|hold|kill5|later|slow|gone) ;; *) no_answer "unknown run: $run" ;; esac
done
PLUGIN="$(cd "$PLUGIN" 2>/dev/null && pwd)" && [ -f "$PLUGIN/persist.tmux" ] || no_answer "no persist.tmux in that --plugin folder"
for tool in perl pgrep script tar; do
	command -v "$tool" >/dev/null || no_answer "$tool is missing"
done

# --- limits, in seconds ---
CONFIG_LIMIT=61     # S4.3: 60 s, and the times are whole seconds
SLEEP_LIMIT=59      # for the plugin's own sleep: its start takes time as well
CONFIG_WAIT=85      # how long to look for that end, to tell a late one from none
ANSWER_LIMIT=65     # S4.4
RESTORE_LIMIT=150   # from the end of the config until no process of the plugin is left
RUN_LIMIT=450       # longer than all these together: after it, the run has no answer
CALL_LIMIT=10       # one tmux call
PLUGIN_LIMIT=90     # for the plugin to end by itself after its server is gone
LEFTOVER_LIMIT=900  # what a shell, a stand-in or a client lives at most, if this script is killed with KILL

# --- own folder, own environment ---
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/persist-startup.XXXXXX")" || exit 2
[ -n "$ROOT" ] && [ -d "$ROOT" ] || exit 2
ROOT="$(cd "$ROOT" && pwd -P)" && [ -n "$ROOT" ] || exit 2
RUN="" SOCKET="" CLIENT_JOBS=()

mine() { case "$1" in */persist-startup.??????) [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] ;; *) return 1 ;; esac; }

# exec keeps the alarm, so the command ends by itself, whatever happens to this script.
LIMITED='alarm shift; exec @ARGV or exit 127'
limited() { perl -e "$LIMITED" "$@"; }
# The same for a client's terminal. Its keyboard is a pipe that stays open, because the
# command holds both ends, and nobody types. (On macOS "script" refuses a named pipe.)
# For use with "&" only: because of the exec, $! is the command itself and not a shell
# around it, and that is what gets killed.
exec_quiet_keyboard() {
	exec perl -e '$^F = 255; pipe(R, W) or die; open(STDIN, "<&R") or die; alarm shift; exec @ARGV or exit 127' "$@"
}
now() { perl -MTime::HiRes=time -e 'printf "%.1f", time'; }
since() { perl -MTime::HiRes=time -e 'printf "%.1f", time - $ARGV[0]' "$1"; }
is_job() { local job; for job in $(jobs -rp); do [ "$job" = "$1" ] && return; done; return 1; }

# Prints "<pid> <command line>" for every process with $1 in its command line.
processes() {
	case "$(uname)" in
		Linux) pgrep -af -- "$1" ;;
		*) pgrep -lf -- "$1" ;;
	esac
}

leftovers() {
	processes "$ROOT/"
	[ -f "$RUN/log" ] || return 0
	local pid
	for pid in $(awk -F'\t' '$1 == "shell" { print $4 }' "$RUN/log"); do
		kill -0 "$pid" 2>/dev/null && echo "$pid a shell in a pane"
	done
}
no_leftovers() { [ -z "$(leftovers)" ]; }
# No process may outlive this script, and only the plugin's own can: it may not be killed
# here. Without a server it ends by itself, after its retries or its own time limit. Up
# to then a tmux server that was told to exit waits for it.
wait_for_end() {
	local end=$((SECONDS + PLUGIN_LIMIT)) told=""
	until no_leftovers; do
		[ "$SECONDS" -lt "$end" ] || return
		[ -n "$told" ] || { told=1; echo "    (waiting for processes of the plugin to end)"; }
		sleep 0.1
	done
}

# Servers of calls that named no socket.
end_strays() {
	local socket
	find "$ROOT/stray" -type s | while IFS= read -r socket; do
		limited "$CALL_LIMIT" "$TMUX_BIN" -S "$socket" kill-server 2>/dev/null < /dev/null
		rm -f "$socket"
	done
}

# Ends the run's clients and servers. Moving the socket's folder first makes sure that no
# late call of the plugin starts another server behind our back.
shut_down() {
	local job socket
	[ -n "$RUN" ] || return 0
	: > "$RUN/release"
	: > "$RUN/limit"
	[ ! -d "$RUN/s" ] || mv "$RUN/s" "$RUN/closed"
	socket="$RUN/closed/default"
	[ ! -S "$socket" ] || limited "$CALL_LIMIT" "$TMUX_BIN" -S "$socket" kill-server 2>/dev/null
	end_strays
	for job in $(jobs -rp); do kill -KILL "$job" 2>/dev/null; wait "$job" 2>/dev/null; done
	CLIENT_JOBS=()
}

clean_up() {
	local status=$?
	trap - EXIT
	trap '' INT TERM HUP
	shut_down
	wait_for_end
	[ -z "$RUN" ] || end_strays
	if ! no_leftovers; then
		echo "startup_runs: still running, so $ROOT stays:" >&2
		leftovers >&2
		[ "$status" -ne 0 ] || status=1
	elif [ -n "$KEEP" ]; then
		echo "logs: $ROOT"
	elif mine "$ROOT"; then
		rm -r "$ROOT"
	fi
	exit "$status"
}
trap clean_up EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$ROOT/bin" "$ROOT/home" "$ROOT/stray" || exit 2

ORIGINAL_PATH="$PATH"
# The plugin gets a "sleep" that can be told from others (see find_tmux), this script not.
PROTO_SLEEP="$(type -P sleep)" PROTO_FAST="$FAST" || exit 2
export PROTO_SLEEP PROTO_FAST
sleep() { "$PROTO_SLEEP" "$@"; }
unset TMUX TMUX_PANE ENV BASH_ENV PROMPT_COMMAND XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME
export HOME="$ROOT/home" SHELL=/bin/bash TERM=xterm-256color BASH_SILENCE_DEPRECATION_WARNING=1
# Where a call that names no socket would end up. The folder has to exist: without it
# tmux uses /tmp, and with that the user's own server.
export TMUX_TMPDIR="$ROOT/stray"
[ -n "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" ] || export LANG=en_US.UTF-8

# --- the stand-ins ---
# Log lines: start <program> <$TMUX> <pane> | typed <program> <line>
#            shell <$TMUX> <pane> <pid>     | command <$TMUX> <pane> <command>
cat > "$ROOT/bin/standin" <<'STANDIN'
#!/bin/bash
printf 'start\t%s\t%s\t%s\n' "$1" "$TMUX" "$TMUX_PANE" >> "$PROTO_RUN/log"
while IFS= read -r -t "$PROTO_LEFTOVER" line; do
	printf 'typed\t%s\t%s\n' "$1" "$line" >> "$PROTO_RUN/log"
done
STANDIN
# The shells in the panes log what is run in them, so that a line typed into an idle
# shell is seen as well.
cat > "$ROOT/home/.bash_profile" <<'PROFILE'
TMOUT="$PROTO_LEFTOVER"
PS1='$ '
unset PROMPT_COMMAND HISTFILE
printf 'shell\t%s\t%s\t%s\n' "$TMUX" "$TMUX_PANE" "$$" >> "$PROTO_RUN/log"
trap 'printf "command\t%s\t%s\t%s\n" "$TMUX" "$TMUX_PANE" "$BASH_COMMAND" >> "$PROTO_RUN/log"' DEBUG
PROFILE
echo '. "$HOME/.bash_profile"' > "$ROOT/home/.bashrc"
cat > "$ROOT/bin/mark" <<'MARK'
#!/bin/bash
echo "$1 $2 $(date +%s)" >> "$PROTO_RUN/config"
MARK
# Runs a client, and kills it as soon as "<its file>.kill" is there. Closing its terminal
# is not enough: a client of tmux 3.2a that still waits for the config ignores that.
cat > "$ROOT/bin/client" <<'CLIENT'
#!/bin/bash
file="$1"; shift
exec 8<&0 3<&- 4<&- 5<&- 6<&-   # 3 to 6: the pipe of exec_quiet_keyboard
"$@" <&8 8<&- &
echo $! > "$file"
while [ -n "$(jobs -rp)" ]; do
	[ ! -e "$file.kill" ] || kill -KILL $(jobs -rp)
	"$PROTO_SLEEP" 0.05
done
CLIENT
# The plugin's hook before each session it restores. In "slow" and "gone" the second call
# waits, for 90 s at most.
cat > "$ROOT/bin/restoring" <<'RESTORING'
#!/bin/bash
echo "$TMUX" >> "$PROTO_RUN/restoring"
[ -e "$PROTO_RUN/slow" ] && [ "$(grep -c . "$PROTO_RUN/restoring")" -eq 2 ] || exit 0
: > "$PROTO_RUN/slowed"
: > "$PROTO_RUN/limit"   # the end of the time limit, with --fast
for i in $(seq 900); do
	[ -e "$PROTO_RUN/release" ] && exit
	"$PROTO_SLEEP" 0.1
done
RESTORING
# tmux's hook after a client's session has changed, also when it attaches.
cat > "$ROOT/bin/moved" <<'MOVED'
#!/bin/bash
echo moved >> "$PROTO_RUN/moves"
MOVED
chmod +x "$ROOT"/bin/* || exit 2
export PROTO_LEFTOVER="$LEFTOVER_LIMIT" PROTO_RUN=""

# --- a run's folder, server and clients ---

# Sets RUN and SOCKET. The plugin is copied, so that its processes can be told from
# those of other tmux servers by their path, and so that "hold" can change it.
new_folder() { # name
	RUN="$ROOT/$1" SOCKET="$ROOT/$1/s/default"   # S4.7: only a socket called "default"
	PROTO_RUN="$RUN"
	[ "${#SOCKET}" -le 95 ] || no_answer "the path of the socket is too long for tmux: $SOCKET. Set TMPDIR to a shorter one"
	mkdir "$RUN" "$RUN/s" "$RUN/plugin" "$RUN/snapshots" || no_answer "cannot make $RUN"
	(cd "$PLUGIN" && tar -cf - --exclude ./.git --exclude ./tests --exclude ./video .) |
		tar -xf - -C "$RUN/plugin" || no_answer "cannot copy the plugin"
	[ -x "$RUN/plugin/persist.tmux" ] || no_answer "the copy of the plugin is not complete"
	: > "$RUN/log"
	: > "$RUN/config"
	: > "$RUN/restoring"
	: > "$RUN/moves"
	: > "$RUN/sleeps"
	CLIENT_JOBS=()
	RUN_START="$(now)" RUN_END=$((SECONDS + RUN_LIMIT))
}

write_config() { # load|plain
	local strategy="ps"
	# A sandbox can forbid ps on macOS. On Linux pgrep -l prints no arguments.
	[ "$(uname)" = Linux ] || strategy="pgrep"
	cat > "$RUN/tmux.conf" <<-CONFIG
		run-shell "$ROOT/bin/mark start #{pid}"
		set -g default-shell /bin/bash
		set -g @persist-dir "$RUN/snapshots"
		set -g @persist-processes '~standin'
		set -g @persist-save-command-strategy $strategy
	CONFIG
	[ "$1" = load ] || return 0
	cat >> "$RUN/tmux.conf" <<-CONFIG
		set -g @persist-startup-restore on
		set -g @persist-hook-pre-restore-all "$ROOT/bin/restoring"
		set-hook -g client-session-changed 'run-shell -b "$ROOT/bin/moved"'
		run-shell "$RUN/plugin/persist.tmux"
		run-shell "$ROOT/bin/mark end #{pid}"
	CONFIG
}

t() { limited "$CALL_LIMIT" "$TMUX_BIN" -S "$SOCKET" "$@" 2>/dev/null < /dev/null; }

wait_for() { # seconds condition...
	local end=$((SECONDS + $1)); shift
	[ "$end" -le "$RUN_END" ] || end="$RUN_END"
	until "$@"; do
		[ "$SECONDS" -lt "$end" ] || { "$@"; return; }
		sleep 0.1
	done
}

# Starts client $1 in a terminal of its own, which "script" provides.
start_client() { # number tmux-arguments...
	local n="$1" command; shift
	set -- "$ROOT/bin/client" "$RUN/client$n.pid" "$TMUX_BIN" -S "$SOCKET" -f "$RUN/tmux.conf" "$@"
	now > "$RUN/client$n.started"
	case "$(uname)" in
		Linux)
			printf -v command '%q ' "$@"
			exec_quiet_keyboard "$LEFTOVER_LIMIT" script -qec "$command" /dev/null > "$RUN/client$n.screen" 2>&1 & ;;
		*)
			exec_quiet_keyboard "$LEFTOVER_LIMIT" script -q /dev/null "$@" > "$RUN/client$n.screen" 2>&1 & ;;
	esac
	CLIENT_JOBS[$n]=$!
	wait_for 10 test -s "$RUN/client$n.pid" || no_answer "client $n did not start: $(cat "$RUN/client$n.screen")"
}

# tmux switches to the alternate screen once the client's command has succeeded. Reading
# this from the screen needs no tmux call, which could change what is being tested.
client_in() { grep -q '1049h' "$RUN/client$1.screen"; }
client_settled() { client_in "$1" || ! is_job "${CLIENT_JOBS[$1]}"; }
wait_client() { # number. Sets WAITED, and is true if the client got in
	wait_for "$ANSWER_LIMIT" client_settled "$1"
	WAITED="$(since "$(cat "$RUN/client$1.started")")"
	client_in "$1"
}
why_not_in() { # number
	if is_job "${CLIENT_JOBS[$1]}"; then
		echo "still waiting after $WAITED s"
	else
		echo "refused after $WAITED s: $(tr -d '\r\004\010' < "$RUN/client$1.screen" | sed 's/\^D//' | grep . | tail -1)"
	fi
}
client_session() { # number
	t list-clients -F '#{client_pid} #{session_name}' | awk -v pid="$(cat "$RUN/client$1.pid")" '$1 == pid { print $2 }'
}

client_is_in() { # number session. Prints what is wrong
	local session
	session="$(client_session "$1")"
	[ "$session" = "$2" ] || echo "client $1 is in '$session'"
}
# A client that is moved away and back is seen by this. Only the number of moves can be
# relied on: the hook can run late, and on 3.2a it does not know which client has moved.
moved_clients() {
	local moves clients
	moves="$(grep -c . "$RUN/moves")" clients="$(grep -l '1049h' "$RUN"/client*.screen | grep -c .)"
	# While the config goes on, the hook does not run.
	[ "$moves" -eq "$clients" ] || { [ "$moves" -lt "$clients" ] && ! config_ended; } || echo "$clients clients got in, and changed session $moves times, the first time included"
}

exited() { ! kill -0 "$1" 2>/dev/null; }
client_gone() { local pid; pid="$(cat "$RUN/client$1.pid" 2>/dev/null)" && [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; }
# Kills client $1 and closes its terminal.
close_client() {
	: > "$RUN/client$1.pid.kill"
	wait_for 5 client_gone "$1" || no_answer "client $1 cannot be killed"
	! is_job "${CLIENT_JOBS[$1]}" || kill -KILL "${CLIENT_JOBS[$1]}"
	wait "${CLIENT_JOBS[$1]}" 2>/dev/null
}

# --- saved sessions ---

# Sets up the sessions, saves them with the plugin, and keeps in $FIXTURE: snapshots/,
# "panes" (every pane's place), "programs" (program, place) and "saved" (see saved_panes).
make_fixture() {
	local i name program=0 place session file terminal
	new_folder "$1-saved"
	FIXTURE="$RUN"
	write_config plain
	: > "$RUN/programs"
	: > "$RUN/names"
	for i in $(seq "$SESSIONS"); do
		# "main" is in the middle of the order in which "all" goes through the sessions.
		if [ "$i" -eq $(( (SESSIONS + 1) / 2 )) ]; then name=main
		elif [ "$i" -lt $(( (SESSIONS + 1) / 2 )) ]; then name="$(printf 'a%02d' "$i")"
		else name="$(printf 'z%02d' "$i")"; fi
		echo "$name" >> "$RUN/names"
		limited "$CALL_LIMIT" "$TMUX_BIN" -S "$SOCKET" -f "$RUN/tmux.conf" new-session -d -s "$name" < /dev/null ||
			no_answer "fixture: cannot create session $name"
		program=$((program + 1)); printf 'p%02d\t%s:0.0\n' "$program" "$name" >> "$RUN/programs"
		if [ "$name" = main ]; then
			t split-window -d -t "$name:0" || no_answer "fixture: cannot split"
			program=$((program + 1)); printf 'p%02d\t%s:0.1\n' "$program" "$name" >> "$RUN/programs"
		fi
	done
	[ -s "$RUN/config" ] || no_answer "fixture: tmux does not read the config file"
	# One window with an idle shell, where nothing may be typed.
	t new-window -d -t "$name:1" || no_answer "fixture: cannot add a window"
	TARGET="$(tail -1 "$RUN/names")"   # the last one that is restored
	t new-session -d -s old || no_answer "fixture: cannot create session old"
	t list-panes -a -F '#{session_name}:#{window_index}.#{pane_index}' | grep -v '^old:0\.0$' | sort > "$RUN/panes"
	[ "$(grep -c . "$RUN/panes")" -eq $((SESSIONS + 2)) ] || no_answer "fixture: $(grep -c . "$RUN/panes") panes, not $((SESSIONS + 2))"
	wait_for 30 all_shells_up || no_answer "fixture: the shells do not start"
	while IFS=$'\t' read -r program place; do
		t send-keys -t "$place" "$ROOT/bin/standin $program" Enter
	done < "$RUN/programs"
	# Without this, restores keep panes that they should replace, and the verdict is wrong.
	terminal="$(t list-panes -t "$TARGET:0" -F '#{pane_tty} #{pane_pid}')"
	terminal="${terminal%%$'\n'*}"
	ps -o pid= -t "$(echo "${terminal% *}" | sed 's,^/dev/,,')" 2>/dev/null | tr -d ' ' | grep -qx "${terminal#* }" ||
		no_answer "ps does not list the shell of a terminal"
	t send-keys -t old:0.0 "$ROOT/bin/standin p99" Enter
	wait_for 30 all_started && wait_for 30 grep -q '^start	p99	' "$RUN/log" ||
		no_answer "fixture: the programs do not start"

	# In the background, because a trap has to wait for a command in the foreground.
	{ exec perl -e "$LIMITED" 120 "$TMUX_BIN" -S "$SOCKET" run-shell "$RUN/plugin/scripts/save.sh quiet all"; } < /dev/null > "$RUN/save.out" 2>&1 &
	wait $! || no_answer "fixture: the save failed: $(cat "$RUN/save.out")"
	while IFS=$'\t' read -r program place; do
		session="${place%%:*}"
		tar -xzOf "$RUN/snapshots/${session}_last" ./layout 2>/dev/null |
			grep "^pane" | grep -q "standin $program\$" || no_answer "fixture: $program is not in the snapshot of $session"
	done < "$RUN/programs"
	# Make the snapshot of "old" 30 days old, in name and file time.
	file="$(readlink "$RUN/snapshots/old_last")" && [ -n "$file" ] || no_answer "fixture: old is not saved"
	mv "$RUN/snapshots/${file##*/}" "$RUN/snapshots/old_20200101T000000.tgz" &&
		ln -sf old_20200101T000000.tgz "$RUN/snapshots/old_last" &&
		perl -MPOSIX=strftime -e 'exec "touch", "-h", "-t", strftime("%Y%m%d%H%M.%S", localtime(time - 30 * 86400)), @ARGV' \
			"$RUN/snapshots/old_last" "$RUN/snapshots/old_20200101T000000.tgz" || no_answer "fixture: cannot make a snapshot old"
	saved_panes > "$RUN/saved"
	[ "$(grep -c standin "$RUN/saved")" -eq $((SESSIONS + 2)) ] || no_answer "fixture: the snapshots cannot be read"
	shut_down
	wait_for 15 no_leftovers || no_answer "fixture: left running: $(leftovers)"
}
all_shells_up() { [ "$(grep -c '^shell' "$RUN/log")" -ge $((SESSIONS + 3)) ]; }
# Place and command of every pane in the latest snapshots, except that of "next".
saved_panes() {
	local link name
	for link in "$RUN"/snapshots/*_last; do
		name="${link##*/}"; name="${name%_last}"
		[ "$name" != next ] || continue
		tar -xzOf "$link" ./layout 2>/dev/null |
			awk -F'\t' -v name="$name" '$1 == "pane" { n++; print name " has " $2 ":" $3 "." $6 " " $11 } END { if (!n) print name " has no panes" }'
	done | sort
}
all_started() {
	local program place
	while IFS=$'\t' read -r program place; do
		grep -q "^start	$program	" "$RUN/log" || return
	done < "$FIXTURE/programs"
}

# --- what a run looks at ---

ok() { printf '    ok   - %s\n' "$1"; }
ko() { printf '    FAIL - %s\n' "$1"; RUN_FAILED=$((RUN_FAILED + 1)); }
check() { # problem text: fails if there is a problem
	if [ -z "$1" ]; then ok "$2"; else ko "$2"; printf '%s\n' "$1" | awk 'NR <= 6 { print "             " $0 } END { if (NR > 6) print "             and " NR - 6 " more" }'; fi
}

# The seconds of the longest load of the config, by any server of the run. Nothing while
# the latest load still goes on. One server can load it twice: when the first client is
# killed, tmux reads the config again for the next one.
config_time() {
	awk '$1 == "start" { from[$2] = $3; last = $2 }
		$1 == "end" { if ($3 - from[$2] > max) max = $3 - from[$2]; delete from[$2] }
		END { if (last != "" && !(last in from)) print max + 0 }' "$RUN/config"
}
config_ended() { [ -n "$(config_time)" ]; }
# Nothing of this run is there any more, so waiting is of no use.
all_gone() { [ -z "$(processes "$SOCKET")" ]; }
# Notes the end, because the same server can start to load the config again right away.
# plugin_idle then waits for that load.
config_settled() { { config_ended && ENDED=1; } || all_gone; }
new_server_restores() { [ "$(awk -F, '{ print $2 }' "$RUN/restoring" | sort -u | grep -c .)" -ge 2 ]; }
held() { [ -d "$RUN/held" ]; }
plugin_processes() { processes "$RUN/plugin/" | grep -v "/plugin/sleep "; }   # its scripts
no_sleeps() { [ -z "$(processes "$RUN/plugin/sleep ")" ]; }
# For a whole second: between two steps of a restore there can be an instant without one.
plugin_idle() {
	local i
	for i in 1 2 3 4 5; do
		[ -z "$(plugin_processes)" ] || return
		sleep 0.2
	done
}
client_pids() { cat "$RUN"/client*.pid 2>/dev/null; }
# The tmux processes of this run that are no client of ours. A server keeps the command
# line it was started with, or shows "tmux: server (<socket>)".
servers() {
	processes "$SOCKET" | awk -v clients="$(client_pids | tr '\n' ' ')" '
		BEGIN { n = split(clients, c, " "); for (i = 1; i <= n; i++) client[c[i]] = 1 }
		($2 ~ /(^|\/)tmux:?$/) && !($1 in client) { print $1 }'
	find "$TMUX_TMPDIR" -type s -exec echo "on a socket outside the run:" {} \;
}
one_server() { [ "$(servers)" = "$SERVER" ]; }

# Starts that are missing, doubled, or in the wrong pane. Needs SERVER.
start_problems() {
	t list-panes -a -F "#{pane_id}	#{session_name}:#{window_index}.#{pane_index}" > "$RUN/live"
	awk -F'\t' -v server="$SERVER" '
		FILENAME ~ /programs$/ { want[$1] = $2; order[++n] = $1; next }
		FILENAME ~ /live$/ { place[$1] = $2; next }
		$1 == "start" {
			split($3, tmux, ",")
			if (tmux[2] != server) { if (++old[$2, tmux[2]] == 2) print $2 " started twice on the earlier server " tmux[2] }
			else { count[$2]++; at[$2] = at[$2] " " (($4 in place) ? place[$4] : "a closed pane") }
		}
		END {
			for (i = 1; i <= n; i++) {
				p = order[i]
				if (count[p] != 1) print p " (" want[p] ") started " count[p] + 0 " times" (count[p] ? ", in" at[p] : "")
				else if (at[p] != " " want[p]) print p " started in" at[p] ", not in " want[p]
			}
			for (p in count) if (!(p in want)) print p " must not start, and did in" at[p]
		}' "$FIXTURE/programs" "$RUN/live" "$RUN/log"
}

# Servers that began to restore more sessions than were saved. One more is allowed for:
# a client's own "main" can be restored by the plugin's hook and then looked at again.
restored_twice() {
	awk -F, -v limit="$((SESSIONS + 1))" '{ n[$2]++ } END { for (s in n) if (n[s] > limit) print "server " s " began to restore " n[s] " sessions" }' "$RUN/restoring"
}

# Lines nobody asked for: in a program, or run in a shell.
typed_problems() {
	awk -F'\t' -v standin="$ROOT/bin/standin" '
		$1 == "typed" { print "typed into " $2 ": " $3 }
		$1 == "command" {
			text = $4
			sub(/^(\/[^ ]*\/)?bash /, "", text)
			if (index(text, standin " p") != 1 || length(text) != length(standin) + 4) print "run in the shell of pane " $3 ": " $4
		}' "$RUN/log"
}

# Types one line into every pane and looks for it in the log. It shows that the log does
# see typing, and it brings out a line that was typed without Enter. Writes what has to
# be logged to "probe.want": by the program that was started in the pane, or its shell.
probe() {
	local pane place
	awk -F'\t' -v server="$SERVER" '
		FILENAME ~ /live$/ { if ($2 !~ /^next:/) pane[$1] = 1; next }
		$1 == "start" { split($3, tmux, ","); if (tmux[2] == server) program[$4] = $2 }
		END { for (p in pane) print (p in program) ? "typed\t" program[p] "\t: probe" : "command in a shell" }
	' "$RUN/live" "$RUN/log" | sort > "$RUN/probe.want"
	while IFS=$'\t' read -r pane place; do
		[ "${place%%:*}" = next ] || t send-keys -t "$pane" ": probe" Enter
	done < "$RUN/live"
}
probe_seen() {
	awk -F'\t' '$1 == "typed"; $1 == "command" && $4 == ": probe" { print "command in a shell" }' "$RUN/log" |
		sort > "$RUN/probe.got"
	cmp -s "$RUN/probe.want" "$RUN/probe.got"
}

# --- one run ---

RESULTS="" FAILED_RUNS=0 VOID_RUNS=0 ALL_RUNS=0

one_run() { # version run repetition
	local version="$1" run="$2" rep="$3" old_server="" first="-" next_wait="-" void="" problem="" n times held_for late started restore_time="-" name pause=1 busy=""
	RUN_FAILED=0
	ALL_RUNS=$((ALL_RUNS + 1))
	printf '== tmux %s, %s %s ==\n' "$version" "$run" "$rep"
	new_folder "$version-$run-$rep"
	cp -Rp "$FIXTURE/snapshots/." "$RUN/snapshots/" || no_answer "cannot copy the snapshots"
	write_config load
	if [ "$run" = hold ]; then
		# Only the first process is held, and for 30 s at most.
		{
			echo "if mkdir '$RUN/held' 2>/dev/null; then for _held in \$(seq 300); do [ -e '$RUN/release' ] && break; sleep 0.1; done; fi"
			cat "$PLUGIN/scripts/helpers.sh"
		} > "$RUN/plugin/scripts/helpers.sh" || no_answer "cannot change the copy of helpers.sh"
	fi
	case "$run" in slow|gone) : > "$RUN/slow" ;; esac

	# The start, the kill, and the clients.
	case "$run" in
		normal)
			start_client 1 attach-session -t "=$TARGET"
			if wait_client 1; then first="$WAITED"; else problem="$(why_not_in 1)"; fi
			;;
		slow)
			# S4.3: the session is not there yet when the config has to end.
			start_client 1 attach-session -t "=$TARGET"
			if wait_client 1; then problem="client 1 got in, after $WAITED s"
			elif is_job "${CLIENT_JOBS[1]}"; then problem="client 1: $(why_not_in 1)"; fi
			first="$WAITED"
			[ -e "$RUN/slowed" ] || problem="$problem${problem:+$'\n'}client 1 was not held until a restore was under way: $(why_not_in 1)"
			: > "$RUN/release"
			;;
		gone)
			# S4.4: if the first server exits, the old restore stops, and the new one runs its
			# own. Not before the limit: a server that ends waits for the plugin's parent.
			start_client 1 attach-session -t "=$TARGET"
			wait_client 1
			[ -e "$RUN/slowed" ] || busy="no restore got to its second session"
			first="ended"
			# Until it has exited, the old server refuses clients, and its hooks can take a while.
			old_server="$(t display-message -p '#{pid}')"
			t kill-server
			[ -z "$old_server" ] || wait_for 30 exited "$old_server" || no_answer "the first server does not end"
			start_client 9 new-session -A -s next
			[ -n "$busy" ] || wait_for 30 new_server_restores || busy="the new server restores nothing"
			: > "$RUN/release"
			if wait_client 9; then next_wait="$WAITED"; fi
			;;
		clients)
			# The fourth comes after the restore. The others: together, or spread over it.
			case "$rep" in 1) times="0 0" ;; 2) times="0.5 1" ;; *) times="1 2" ;; esac
			start_client 1 new-session -A -s main
			n=1
			for name in $times; do sleep "$name"; n=$((n + 1)); start_client "$n" new-session -A -s main; done
			for n in 1 2 3; do
				wait_client "$n" || problem="$problem${problem:+$'\n'}client $n: $(why_not_in "$n")"
				[ "$n" -ne 1 ] || first="$WAITED"
			done
			;;
		*)
			start_client 1 attach-session -t "=$TARGET"
			case "$run" in
				hold) wait_for 20 held || no_answer "the plugin did not get to helpers.sh" ;;
				later) sleep 0.5; [ -n "$FAST" ] && pause=3 || pause=70 ;;
				*) sleep "${run#kill}" ;;
			esac
			first="killed"
			if ! grep -q '^start' "$RUN/config"; then void="the config had not started when the first client was killed"
			elif ! is_job "${CLIENT_JOBS[1]}" || config_ended; then void="the config had already ended when the first client was killed"; fi
			close_client 1
			: > "$RUN/release"
			[ "$run" != later ] || : > "$RUN/limit"
			sleep "$pause"
			start_client 9 new-session -A -s next
			: > "$RUN/limit"
			if wait_client 9; then next_wait="$WAITED"; else problem="$(why_not_in 9)"; fi
			;;
	esac

	# Until the config, the restore and the programs are through.
	ENDED=""
	wait_for "$CONFIG_WAIT" config_settled
	if [ -n "$ENDED" ]; then
		wait_for "$RESTORE_LIMIT" plugin_idle || busy="$busy${busy:+$'\n'}not idle $RESTORE_LIMIT s after the config"
		restore_time="$(since "$RUN_START")"
		case "$busy" in *"not idle"*) restore_time="never" ;; esac
	fi
	case "$run" in
		clients)
			start_client 4 new-session -A -s main
			wait_client 4 || problem="$problem${problem:+$'\n'}client 4: $(why_not_in 4)"
			;;
		slow)
			start_client 2 attach-session -t "=$TARGET"
			wait_client 2 || problem="$problem${problem:+$'\n'}client 2, after the restore: $(why_not_in 2)"
			;;
	esac
	if [ "$next_wait" = "-" ] && [ -z "${CLIENT_JOBS[9]:-}" ]; then
		start_client 9 new-session -A -s next
		if wait_client 9; then next_wait="$WAITED"; fi
	fi
	SERVER="$(t display-message -p '#{pid}')"
	if [ -n "$SERVER" ] && [ -n "$ENDED" ]; then
		wait_for 15 all_started
		# The hook of "next", and a save.
		wait_for 20 plugin_idle || busy="$busy${busy:+$'\n'}not idle 20 s after the next client"
		sleep 1   # for a start too many
	fi
	[ -n "$busy" ] || wait_for 2 no_sleeps || busy="without a script that waits for it: $(processes "$RUN/plugin/sleep " | sed "s,$RUN/,,g")"

	started="$(grep -c '^start' "$RUN/config")"
	held_for="$(config_time)"
	if [ -z "$held_for" ]; then
		late="no end after $(since "$RUN_START") s. Running: $(plugin_processes | sed "s,$RUN/,,g" | awk '{ print $3 }' | sort -u | tr '\n' ' ')"
	elif [ "$held_for" -gt "$CONFIG_LIMIT" ]; then
		late="after $held_for s"
	else
		late=""
	fi
	check "$late" "every load of the config ends within 60 s (S4.3, S4.4)"

	problem="$(awk -v limit="$SLEEP_LIMIT" '$1 > limit { print "sleep " $1 }' "$RUN/sleeps" | sort -u)"
	check "$problem" "the plugin never sleeps for more than $SLEEP_LIMIT s (S4.3)"

	# S4.2, S4.8: where the clients are.
	case "$run" in
		normal)
			[ -n "$problem" ] || problem="$(client_is_in 1 "$TARGET")"
			check "$problem" "the first client waits, gets in, and is in $TARGET (S4.2)"
			;;
		slow)
			[ -n "$problem" ] || problem="$(client_is_in 2 "$TARGET")"
			check "$problem" "the first client is refused at the limit, and a later one gets into $TARGET (S4.3)"
			;;
		clients)
			for n in 1 2 3 4; do
				name="$(client_is_in "$n" main)"
				[ -z "$name" ] || problem="$problem${problem:+$'\n'}$name"
			done
			check "$problem" "all four clients are in main (S4.8)"
			;;
	esac
	problem=""
	[ "$next_wait" != "-" ] || problem="$(why_not_in 9)"
	[ -n "$problem" ] || problem="$(client_is_in 9 next)"
	check "$problem" "the next client gets in within $ANSWER_LIMIT s (S4.4)"

	check "$(moved_clients)" "no client is moved to another session (S4.2, S3.19)"

	problem=""
	if [ -z "$SERVER" ]; then
		problem="no server answers"
	else
		wait_for 5 one_server || problem="$(servers | tr '\n' ' ')"
	fi
	check "$problem" "exactly one server remains (S4.4)"

	# S4.2, S4.4, S4.8: each session once, with its panes, and no session besides.
	t list-panes -a -F '#{session_name}:#{window_index}.#{pane_index}' | grep -v '^next:0\.0$' | sort > "$RUN/panes"
	problem="$(diff "$FIXTURE/panes" "$RUN/panes" | sed -n 's/^</missing:/p; s/^>/extra:/p')"
	check "$problem" "every session is there once, with its panes, and not the old one (S4.2, S4.4, S4.8, S3.14)"
	check "$(restored_twice)" "no server restores twice (S4.5)"

	check "$(start_problems)" "every program started once, in its own pane (S4.2, S4.4, S4.8)"
	problem="$(typed_problems)"
	if [ -z "$problem" ] && [ -s "$RUN/live" ]; then
		probe
		wait_for 5 probe_seen ||
			problem="after typing one line into every pane (< wanted, > logged):"$'\n'"$(diff "$RUN/probe.want" "$RUN/probe.got" | grep '^[<>]')"
		grep -q '^start' "$RUN/log" || problem="nothing to tell: no program was started"
	elif [ -z "$problem" ]; then
		problem="nothing to tell: no pane is there"
	fi
	check "$problem" "nothing else was typed (S4.2, S4.4)"

	if [ "$run" = normal ]; then
		# The first client detaches, and the plugin's hook saves.
		close_client 1
		sleep 0.5
		wait_for 20 plugin_idle || busy="$busy${busy:+$'\n'}not idle 20 s after the first client has detached"
	fi
	saved_panes > "$RUN/saved"
	check "$(diff "$FIXTURE/saved" "$RUN/saved" | sed -n "s,$ROOT/bin/,,; s/^</was saved:/p; s/^>/now saved:/p")" "every latest snapshot holds the panes and commands it held (X3)"

	# Nothing is left: of the plugin while the server lives, and of anything after it.
	problem="$(plugin_processes | sed "s,$RUN/,,g")"
	if [ -n "$problem" ] && wait_for 10 plugin_idle; then problem=""; fi
	problem="$busy${busy:+${problem:+$'\n'}}$problem"
	shut_down
	wait_for 15 no_leftovers || problem="$problem${problem:+$'\n'}after the end of the server: $(leftovers)"
	check "$problem" "no process is left (S4.4)"

	local verdict=pass
	if [ "$RUN_FAILED" -gt 0 ] && [ "$SECONDS" -ge "$RUN_END" ]; then
		void="this computer is too slow: the run was not over after $RUN_LIMIT s, and then nothing was waited for"
		verdict=VOID; VOID_RUNS=$((VOID_RUNS + 1))
	elif [ "$RUN_FAILED" -gt 0 ]; then verdict=FAIL; FAILED_RUNS=$((FAILED_RUNS + 1))
	elif [ -n "$void" ]; then verdict=VOID; VOID_RUNS=$((VOID_RUNS + 1)); fi
	[ -z "$void" ] || echo "    note - no answer: $void"
	printf '    %s. First client: %s s. Next client: %s s. Longest load of the config: %s s. Until the plugin was idle: %s s. Loads of the config: %s. Run: %s s\n' \
		"$verdict" "$first" "$next_wait" "${held_for:-no end}" "$restore_time" "$started" "$(since "$RUN_START")"
	RESULTS="$RESULTS$(printf '%-6s %-8s %-3s %-5s %-12s %-12s %-8s %s' "$version" "$run" "$rep" "$verdict" "$first" "$next_wait" "${held_for:-no end}" "$restore_time")"$'\n'
	wait_for_end || no_answer "processes of this run are still there, and would disturb the next one"
}

# --- all runs ---

find_tmux() { # version. Sets TMUX_BIN, and puts it first in PATH for the plugin
	local candidate
	for candidate in ${BIN_DIR:+"$BIN_DIR/$1/tmux"} "$(PATH="$ORIGINAL_PATH" command -v tmux)"; do
		[ -x "$candidate" ] && [ "$("$candidate" -V)" = "tmux $1" ] || continue
		mkdir "$ROOT/bin/$1" && ln -s "$candidate" "$ROOT/bin/$1/tmux" || no_answer "cannot link tmux $1"
		# With the run's folder in its command line, a "sleep" the plugin leaves is seen. With
		# --fast, one of 30 s or more also ends once "limit" is there.
		cat > "$ROOT/bin/$1/sleep" <<-'SLEEP'
			#!/bin/bash
			echo "$*" >> "$PROTO_RUN/sleeps"
			if [ -n "$PROTO_FAST" ] && [[ "$*" =~ ^[0-9]+$ ]] && [ "$1" -ge 30 ]; then
				exec -a "$PROTO_RUN/plugin/sleep" perl -e 'for (1 .. 20 * $ARGV[1]) { exit if -e $ARGV[0]; select undef, undef, undef, 0.05 }' "$PROTO_RUN/limit" "$1"
			fi
			exec -a "$PROTO_RUN/plugin/sleep" "$PROTO_SLEEP" "$@"
		SLEEP
		chmod +x "$ROOT/bin/$1/sleep" || no_answer "cannot make a sleep"
		# The plugin keeps every pane whose processes it cannot list. The sandbox of some
		# machines blocks ps. Then this answers the plugin's one call for a terminal.
		if ! ps -p $$ > /dev/null 2>&1; then
			[ -z "${CI:-}" ] && command -v lsof >/dev/null || no_answer "ps does not work here"
			cat > "$ROOT/bin/$1/ps" <<-'PS'
				#!/bin/bash
				[ "$#" = 4 ] && [ "$1 $2 $3" = "-o pid= -t" ] && [ -n "$4" ] || { echo "ps: Operation not permitted" >&2; exit 126; }
				pids="$(lsof -t "/dev/$4" 2>/dev/null)" all=""
				while [ -n "$pids" ]; do
					new=""
					for pid in $pids; do
						case " $all " in *" $pid "*) continue ;; esac
						all="$all $pid"
						new="$new $(pgrep -P "$pid")"
					done
					pids="$(echo $new)"
				done
				[ -n "$all" ] && printf '%s\n' $all
			PS
			chmod +x "$ROOT/bin/$1/ps" || no_answer "cannot make a ps"
		fi
		TMUX_BIN="$ROOT/bin/$1/tmux"
		export PATH="$ROOT/bin/$1:$ORIGINAL_PATH"
		return
	done
	no_answer "no tmux $1 in '${BIN_DIR:-(no --bin-dir)}' or PATH"
}

for version in $VERSIONS; do
	find_tmux "$version"
	make_fixture "$version"
	for run in $RUNS; do
		for rep in $(seq "$REPS"); do
			case "$run" in hold|kill5|later|slow|gone) [ "$rep" -eq 1 ] || continue ;; esac
			one_run "$version" "$run" "$rep"
		done
	done
done

echo
echo "plugin: $PLUGIN, $SESSIONS sessions with $((SESSIONS + 1)) programs, $SECONDS s"
printf '%-6s %-8s %-3s %-5s %-12s %-12s %-8s %s\n' tmux run rep "" "1st client s" "next client" "config s" "plugin idle after s"
printf '%s' "$RESULTS"
echo "$ALL_RUNS runs: $((ALL_RUNS - FAILED_RUNS - VOID_RUNS)) passed, $FAILED_RUNS failed, $VOID_RUNS void"
[ "$FAILED_RUNS" -eq 0 ] || exit 1
[ "$VOID_RUNS" -eq 0 ] || exit 2
