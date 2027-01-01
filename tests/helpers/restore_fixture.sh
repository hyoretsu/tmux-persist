#!/usr/bin/env bash
#
# Live sessions in every state of use, snapshots written by hand, and restores that
# can be held. Source this after test_helpers.sh, stand_ins.sh and save_fixture.sh.
# Runs (start_run, finish_run, ...) come from save_fixture.sh.
#
# A pane is proved to be alive by its processes, never by a pane count. Programs are
# "prog <id>": it logs its start and every line it reads, because a command typed into
# a running program starts nothing.

RESTORE="$PLUGIN_DIR/scripts/restore.sh"
SERVER_PID=""
# Seconds until a gate must be reached, and until it opens by itself, on a busy machine.
SI_WAIT_LIMIT=25
export SI_HOLD_LIMIT=40
# The call that types a command (send-keys or paste-buffer), and the one that first has its
# text (send-keys, load-buffer or set-buffer).
TYPING='tmux *if-shell*[nt][de]-[kb][eu][yf][sf][ e]*'
FILLING='tmux *[dt]-[kb][eu][yf][sf][ e]*'
SHELL_COMMAND="env PS1=RDY HISTFILE= /bin/bash --norc --noprofile"

write_prog() { # folder
	cat > "$1/prog" <<EOF
#!/bin/bash
echo "\$1 \$\$" >> "$WORK/starts"
echo "RUN_\$1"
while IFS= read -r line; do echo "\$1 \$line" >> "$WORK/reads"; done
EOF
	chmod +x "$1/prog"
}

restore_setup() {
	make_test_folder pw
	WORK="$made_folder"
	trap_stops restore_cleanup
	mkdir "$WORK/runs" "$WORK/bin" "$WORK/t" "$WORK/persist" "$WORK/panes" "$WORK/home" || stop_file "cannot make folders in $WORK"
	: > "$WORK/starts"
	: > "$WORK/reads"
	DIR="$WORK/persist"
	TEST_PERSIST_DIR="$DIR"
	SABOTAGE_SCRIPT="$WORK/sabotage.sh"
	check_folders
	export TMUX_TMPDIR="$WORK/t"
	write_prog "$WORK/bin"
	# A pane gets the PATH of the client that creates it.
	export PATH="$WORK/bin:$PATH"
	# For the one case with a login shell. /etc/profile may set PATH.
	export HOME="$WORK/home" BASH_SILENCE_DEPRECATION_WARNING=1
	printf '%s\n' "PATH='$WORK/bin':\$PATH" PS1=RDY HISTFILE= > "$HOME/.bash_profile"
	si_setup "$WORK/si"
	si_guard "$WORK"
	si_ps terminal
	start_server
}

# The plugin is not loaded. Settings that a case changes, it changes back.
start_server() {
	si_server -L "$TEST_SOCKET" -f /dev/null new-session -d -s _bootstrap -x 80 -y 24 "exec sleep 900"
	tmuxp set -g @persist-dir "$DIR"
	tmuxp set -g default-shell /bin/bash
	tmuxp set -g default-command "$SHELL_COMMAND"
	tmuxp set -g automatic-rename off
	tmuxp set -g message-limit 10000
	tmuxp set -g @persist-save-on-exit off
	tmuxp set -g @persist-auto-restore off
	tmuxp set -g @persist-processes prog
	/bin/ps -p $$ >/dev/null 2>&1 || tmuxp set -g @persist-save-command-strategy pgrep
	tmuxp run-shell "echo \$TMUX > '$WORK/tmux'"
	PLUGIN_TMUX="$(cat "$WORK/tmux")"
	SERVER_PID="${PLUGIN_TMUX#*,}"
	SERVER_PID="${SERVER_PID%%,*}"
	check_server
}
end_server() {
	tmuxp kill-server 2>/dev/null
	[ -z "$SERVER_PID" ] || _wait_for_end "$SERVER_PID" 10
}

restore_teardown() {
	assert_eq "$(find "$WORK/t" -name default)" "" "no script started another server"
	restore_cleanup
}
restore_cleanup() {
	local pid
	for pid in $(jobs -rp); do end_process "$pid"; done
	[ -z "$SI_DIR" ] || ( si_reset )   # which can end its shell
	check_folders
	outer kill-server 2>/dev/null
	end_server
	rm -r "$WORK"
	trap - EXIT
}

# Runs the cases, or only those named in $ONLY.
run_cases() { # function...
	local case
	for case in "$@"; do
		[ -n "$ONLY" ] && [[ " $ONLY " != *" $case "* ]] || "$case"
	done
}

# --- live sessions ---

# A session name may be anything, so sessions are addressed by their id.
# With no id, tmux would take the current session.
list_panes_of() { # session format
	local id="$(id_of "$1")"
	[ -z "$id" ] || tmuxp list-panes -s -t "$id:" -F "$2" 2>/dev/null
}
live_panes() { list_panes_of "$1" '#{pane_id}'; } # session
pane_value() { # pane format
	tmuxp list-panes -a -F "#{pane_id} $2" 2>/dev/null | awk -v p="$1" '$1 == p { sub(/^[^ ]* /, ""); print; exit }'
}
session_value() { # exact name, format
	tmuxp list-sessions -F "$2	#{session_name}" 2>/dev/null |
		while IFS= read -r line; do [ "${line#*	}" = "$1" ] && echo "${line%%	*}"; done
}
created_at() { session_value "$1" '#{session_created}'; } # session
id_of()      { session_value "$1" '#{session_id}'; }      # session
session_names() { tmuxp list-sessions -F '#{session_name}' 2>/dev/null | LC_ALL=C sort | tr '\n' ' '; }

screen() { tmuxp capture-pane -p -J -S -300 -t "$1" 2>/dev/null | sed 's/ *$//' | awk 'NF { last = NR } { l[NR] = $0 } END { for (i = 1; i <= last; i++) print l[i] }'; } # pane
at_prompt() { [ "$(screen "$1" | tail -1)" = RDY ]; }
wait_prompt() { poll_until 10 at_prompt "$1" || _ko "setup: no prompt in $1"; } # pane
type_line() { tmuxp send-keys -t "$1" -l "$2"; tmuxp send-keys -t "$1" Enter; } # pane text

# Creates idle sessions of 80x24, then waits for their shells. Sets $pane to the last.
new_idle() { # session...
	local session
	for session in "$@"; do tmuxp new-session -d -s "$session" -x 80 -y 24; done
	for session in "$@"; do pane="$(live_panes "$session")"; wait_prompt "$pane"; done
}

starts_of() { grep -c "^$1 " "$WORK/starts"; } # program id
runs() { [ "$(starts_of "$1")" -ge 1 ]; }
process_of() { awk -v p="$1" '$1 == p { n = $2 } END { print n }' "$WORK/starts"; } # program id
lines_read_by() { grep -c "^$1 " "$WORK/reads"; } # program id

# Each of these sets $job to the process that they start in an idle pane.
run_program() { # pane id
	type_line "$1" "prog $2"
	poll_until 10 runs "$2" || _ko "setup: prog $2 does not run"
	job="$(process_of "$2")"
}
_runs_cat() { [ "$(pane_value "$1" '#{pane_current_command}')" = cat ]; }
run_cat() { # pane
	type_line "$1" cat
	poll_until 10 _runs_cat "$1" || _ko "setup: cat does not run"
	_child_of "$(pane_value "$1" '#{pane_pid}')" || _ko "setup: no process of cat"
}
run_background_job() { # pane [redirections]
	rm -f "$WORK/job"
	type_line "$1" "sleep 600 $2 & echo \$! > $WORK/job"
	poll_until 10 test -s "$WORK/job" || _ko "setup: no background job"
	job="$(cat "$WORK/job")"
	wait_prompt "$1"
}
_child_of() { job="$(pgrep -P "$1" | head -1)"; [ -n "$job" ]; }
run_stopped_job() { # pane
	type_line "$1" "sleep 600"
	poll_until 10 _child_of "$(pane_value "$1" '#{pane_pid}')" || _ko "setup: no job to stop"
	tmuxp send-keys -t "$1" C-z
	wait_prompt "$1"
}

# Notes a pane, its shell, a process in it and its screen.
note_pane() { # label pane [process]
	printf '%s\n' "$2" "$(pane_value "$2" '#{pane_pid}')" "$3" > "$WORK/panes/$1"
	screen "$2" > "$WORK/panes/$1.screen"
}
# The noted pane has the same processes, and nothing was typed into it.
assert_survives() { # noted-label label
	local pane pid job fault=""
	{ read -r pane; read -r pid; read -r job; } < "$WORK/panes/$1"
	if [ -z "$pane" ] || [ -z "$pid" ] || [ "$(pane_value "$pane" '#{pane_pid}')" != "$pid" ]; then fault="pane $pane was killed"
	elif ! kill -0 "$pid" 2>/dev/null; then fault="its process ended"
	elif [ -n "$job" ] && ! kill -0 "$job" 2>/dev/null; then fault="the job in it ended"
	elif [ "$(screen "$pane")" != "$(cat "$WORK/panes/$1.screen")" ]; then fault="its text changed: $(screen "$pane" | diff "$WORK/panes/$1.screen" - | grep '^[<>]' | head -3 | tr '\n' ' ')"
	fi
	[ -z "$fault" ] && _ok "$2" || _ko "$2 ($fault)"
}
# The same for a pane whose size may change, which moves its text.
assert_survives_resized() { # noted-label label
	local pane="$(head -1 "$WORK/panes/$1")" words
	words="$(screen "$pane" | tr -d ' \n')"
	assert_eq "$(pane_value "$pane" '#{pane_pid}') $words" "$(sed -n 2p "$WORK/panes/$1") $(tr -d ' \n' < "$WORK/panes/$1.screen")" "$2"
}
assert_removed() { # noted-label label
	local pane="$(head -1 "$WORK/panes/$1")"
	assert_eq "$(pane_value "$pane" '#{pane_id}')$(tmuxp list-panes -a -F '#{pane_id}' | grep -cx "$pane")" "0" "$2"
}
assert_started() { assert_eq "$(starts_of "$1")" "$2" "$3"; } # program id, times, label
wait_started() { poll_until 10 runs "$1"; }
# Each program runs, was started once, and read no command that came later.
assert_started_once() { # label program-id...
	local label="$1" id; shift
	for id in "$@"; do wait_started "$id"; done
	for id in "$@"; do assert_eq "$(starts_of "$id") $(lines_read_by "$id")" "1 0" "$label: $id is started once"; done
}
# "<window>.<pane> <window name> <active window><active pane>", for each pane
listing() { list_panes_of "$1" '#{window_index}.#{pane_index} #{window_name} #{window_active}#{pane_active}' | tr '\n' '|'; } # session

# Otherwise the age of its session alone would have saved a pane.
assert_young() { # label session...
	local label="$1" session created old=""; shift
	for session in "$@"; do
		created="$(created_at "$session")"
		[ -n "$created" ] && [ $(($(date +%s) - created)) -ge 60 ] && old="$old $session"
	done
	assert_eq "$old" "" "$label: the sessions are still under a minute old"
}
# The state says that a pane was created, at a time between <start> and now.
assert_done_since() { # start session label
	local state="$(state_of "$2")" time
	time="${state#done-}"
	case "$state" in
		done-*[!0-9]*|done-) ;;
		done-*) [ "$time" -ge "$1" ] && [ "$time" -le "$(date +%s)" ] && { _ok "$3: the state is done since now"; return; } ;;
	esac
	_ko "$3: the state is done since now (got '$state')"
}
# The plugin's clock runs, and shows this age for a session.
appear_aged() { # session seconds
	local offset=$(( $(created_at "$1") + $2 - $(date +%s) ))
	[ "$offset" -lt 0 ] || offset="+$offset"
	si_clock epoch "$offset"
}
# The plugin's clock stands still at this age. Only for restores that wait for nothing.
freeze_aged() { si_clock epoch $(( $(created_at "$1") + $2 )); } # session seconds

# Everything a restore could change: panes, windows, clients, states and hooks.
fingerprint() {
	tmuxp list-panes -a -F '#{session_id} #{session_name} #{window_id} #{window_index} #{window_name} #{window_flags} #{window_layout} #{pane_id} #{pane_index} #{pane_pid} #{pane_active} #{pane_width}x#{pane_height} #{pane_title}'
	tmuxp list-windows -a -F '#{session_id} #{window_id}' | while read -r session window; do
		echo "$session $window $(tmuxp show-window-options -v -t "$window" automatic-rename 2>/dev/null)"
	done
	tmuxp list-sessions -F '#{session_id}' | while read -r session; do
		echo "$session $(tmuxp show-options -qv -t "$session:" @persist-session)"
	done
	tmuxp list-clients -F '#{client_tty} #{client_session}' 2>/dev/null
	tmuxp show-hooks -g 2>/dev/null
}

# First check of every file: the plugin's own call lists a background job.
assert_ps_works() {
	local tty listed
	new_idle pscheck
	run_background_job "$pane" "</dev/null >/dev/null 2>&1"
	tty="$(pane_value "$pane" '#{pane_tty}')"
	listed=" $( (si_exec check ps -o pid= -t "${tty#/dev/}") | tr -s ' \n' ' ') "
	assert_contains "$listed" " $job " "ps lists a background job of a terminal"
	assert_contains "$listed" " $(pane_value "$pane" '#{pane_pid}') " "ps lists the shell of a terminal"
	tmuxp kill-session -t pscheck
	si_check "ps"
	si_reset
	si_ps terminal
}

# Ends a case: every gate as planned, and no session, snapshot or setting left.
end_case() { # label
	check_folders
	# The next call would start another server, where no restore finds a snapshot.
	! _ended "$SERVER_PID" || stop_file "$1: the test server has ended"
	si_check "$1"
	si_reset
	si_ps terminal
	kill_sessions
	tmuxp set-hook -gu client-attached
	tmuxp set -g default-command "$SHELL_COMMAND"
	tmuxp set -g @persist-restore-cutoff ""
	empty_persist_dir
	: > "$WORK/starts"
	: > "$WORK/reads"
	[ ! -e "$WORK/hooks" ] || : > "$WORK/hooks"
}
KEPT_SESSION=""   # goes on from case to case
kill_sessions() {
	local id name
	tmuxp list-sessions -F '#{session_id} #{session_name}' | while read -r id name; do
		[ "$name" = _bootstrap ] || [ "$name" = "${KEPT_SESSION:-_bootstrap}" ] || tmuxp kill-session -t "$id"
	done
}

# --- names ---

# Sets $reported to the name that this tmux shows for a session with this name.
reported_name() { # name
	local id text="$1"
	case "$text" in *\;) text="${text%;}\\;" ;; esac
	id="$(tmuxp new-session -d -P -F '#{session_id}' -s naming "exec sleep 60")"
	tmuxp set-option -t "$id:" @typed "$text"
	tmuxp rename-session -t "$id:" '#{@typed}' 2>/dev/null
	reported="$(tmuxp list-sessions -F '#{session_id} #{session_name}' | while read -r sid name; do [ "$sid" = "$id" ] && printf '%s\n' "$name"; done)"
	tmuxp kill-session -t "$id:"
	[ "$reported" != naming ] || _ko "setup: tmux takes the name $1"
}
assert_only_sessions() { # label session...
	local label="$1"; shift
	assert_eq "$(session_names)" "$(printf '%s\n' _bootstrap "$@" | LC_ALL=C sort | tr '\n' ' ')" "$label: no other session"
}

# --- snapshots ---

_field="$(printf '\t')"

# A layout as tmux writes it, with its checksum.
layout_text() { # layout without checksum
	local text="$1" sum=0 i code
	for ((i = 0; i < ${#text}; i++)); do
		printf -v code %d "'${text:$i:1}"
		sum=$(( ((sum >> 1) + ((sum & 1) << 15) + code) & 65535 ))
	done
	printf '%04x,%s' "$sum" "$text"
}

# begin_snapshot, then its windows and panes, then end_snapshot.
begin_snapshot() { # session
	check_folders
	snapshot_session="$1"
	remove_own "$WORK/snapshot"
	mkdir -p "$WORK/snapshot/pane_contents"
	: > "$WORK/snapshot/layout"
}
_layout_line() { local IFS="$_field"; printf '%s\n' "$*" >> "$WORK/snapshot/layout"; }
add_window() { # index name [active 0|1] [flags] [layout] [automatic-rename]
	_layout_line window "$snapshot_session" "$1" ":$2" "${3:-0}" ":$4" "${5:-even-vertical}" "${6:-off}"
}
add_pane() { # window pane command [text] [active 0|1] [title] [window flags]
	local directory="${pane_directory:-/}"
	_layout_line pane "$snapshot_session" "$1" 0 ":$7" "$2" "${6:-saved}" ":$directory" "${5:-0}" bash ":$3"
	[ -z "$4" ] || printf '%s\n' "$4" > "$WORK/snapshot/pane_contents/pane-$snapshot_session:$1.$2"
}
add_group_line() { # original [last window] [active window]
	_layout_line grouped_session "$snapshot_session" "$1" ":$2" ":$3"
}
# Publishes it as the latest one. Sets $made to its name.
end_snapshot() { # [seconds ago] [time in the name]
	local name="${snapshot_session}_${2:-20260101T000000}"
	if [ "$FORMAT" = separate ]; then
		made="$name.txt"
		cp "$WORK/snapshot/layout" "$DIR/$made"
		tar czf "$DIR/${name}_pane_contents.tgz" -C "$WORK/snapshot" ./pane_contents
	else
		made="$name.tgz"
		tar czf "$DIR/$made" -C "$WORK/snapshot" ./layout ./pane_contents
	fi
	[ -z "$1" ] || age_snapshot "$made" "$1"
	point_last "$snapshot_session" "$made"
}
# Sets the time of a snapshot file, to the second.
time_snapshot() { # snapshot name, epoch
	local try
	for try in 1 2 3 4 5; do
		age_snapshot "$1" $(( $(date +%s) - $2 ))
		[ "$(stat -c %Y "$DIR/$1" 2>/dev/null || stat -f %m "$DIR/$1")" = "$2" ] && return
	done
	_ko "setup: the time of $1"
}
# One window "saved" with one pane that runs "prog saved_<session>".
lone_snapshot() { # session...
	local session
	for session in "$@"; do
		begin_snapshot "$session"
		add_window 0 saved 1 '*'
		add_pane 0 0 "prog saved_$session" "" 1
		end_snapshot
	done
}
# Two panes in the first window and one in the next. The programs are "<id prefix>_0_0",
# "_0_1" and "_1_0", whatever the number of the first window is.
three_pane_snapshot() { # session id-prefix [first window]
	local first="${3:-0}"
	begin_snapshot "$1"
	add_window "$first" first 1 '*'
	add_window $((first + 1)) second
	add_pane "$first" 0 "prog $2_0_0" "" 1
	add_pane "$first" 1 "prog $2_0_1"
	add_pane $((first + 1)) 0 "prog $2_1_0" "" 1
	end_snapshot
}
assert_three_panes() { # session id-prefix label [first window]
	local first="${4:-0}"
	assert_started_once "$3" "$2_0_0" "$2_0_1" "$2_1_0"
	assert_eq "$(listing "$1")" "$first.0 first 11|$first.1 first 10|$((first + 1)).0 second 01|" "$3: windows and panes as saved"
}

# Two windows with a program each, and their texts.
two_window_snapshot() { # session
	begin_snapshot "$1"
	add_window 0 first 1 '*'
	add_window 1 second
	add_pane 0 0 "prog $1_0" "OWN_$1_0" 1
	add_pane 1 0 "prog $1_1" "OWN_$1_1" 1
	end_snapshot
}

# --- restores ---

start_restore_run() { start_run "$1" "$RESTORE" "${@:2}"; } # run [arguments...]
restore_run() { start_restore_run "$@"; finish_run "$1"; }   # run [arguments...]
# Before the n-th command that a run types. The gates before it are open.
hold_typing() { # gate run n
	local i
	for ((i = 1; i < $3; i++)); do
		si_hold "0.$1.$i" "$2" before "$TYPING"
		si_go "0.$1.$i"
	done
	si_hold "$1" "$2" before "$TYPING"
}
# Runs "restore.sh <arguments>" once per session, at the same time: "@" in an argument
# stands for the name, "%" for the id. $ONE_BY_ONE runs them one after the other, for a
# version whose restores disturb each other.
restore_side_by_side() { # "arguments" session...
	local session argument arguments IFS=" "
	for session in "${@:2}"; do
		arguments=()
		for argument in $1; do
			argument="${argument/@/$session}"
			arguments[${#arguments[@]}]="${argument/\%/$(id_of "$session")}"
		done
		start_restore_run "$session" "${arguments[@]}"
		[ -z "$ONE_BY_ONE" ] || finish_run "$session"
	done
	[ -n "$ONE_BY_ONE" ] || for session in "${@:2}"; do finish_run "$session"; done
}
assert_says() { # run text label
	assert_contains "$(run_errors "$1")" "$2" "$3"
}
assert_says_nothing_of() { assert_not_contains "$(run_errors "$1")" "$2" "$3"; } # run text label

# --- a real client, in a pane of a second server, that can press keys ---
OUTER="o$$"
outer() { tmux -L "$OUTER" "$@"; }
_client_is_on() { tmuxp list-clients -F '#{client_session}' | grep -qx "$1"; }
start_client() { # session
	outer -f /dev/null new-session -d -s outer -x 80 -y 25 "TMUX= exec '$(type -P tmux)' -L $TEST_SOCKET attach-session -t '$1'"
	poll_until 10 _client_is_on "$1" || _ko "setup: no client on $1"
}
# The client presses the restore key and the restore ends. tmux runs the second command
# when the first has ended and its output is written. A client that is closed before that
# can stop a server of 3.2a.
restore_by_key() { # label
	rm -f "$WORK/restored"
	tmuxp bind-key C-r run-shell "$RESTORE" \\\; run-shell "touch '$WORK/restored'"
	outer send-keys -t outer C-b C-r
	poll_until 20 test -e "$WORK/restored" || _ko "$1: the restore ends"
	tmuxp unbind-key C-r
}

# --- the plugin's own hook ---
load() { run "${1:-load}" "$PLUGIN_DIR/persist.tmux"; } # [run]
marks() { tmuxp show-options -gqv @persist-marks; }
hook_text() { tmuxp show-hooks -g session-created 2>/dev/null | grep restore; }
is_hook_installed() { [ -n "$(hook_text)" ]; }
assert_all_have_states() { # label
	local session without=""
	for session in $(session_names); do [ -n "$(state_of "$session")" ] || without="$without $session"; done
	assert_eq "$without" "" "$1: every session has a state"
}

# Loads the plugin with auto-restore on. Each call of its hook adds a line to
# $WORK/hooks when it has ended.
load_with_hook() {
	local text
	tmuxp set -g @persist-auto-restore on
	run load "$PLUGIN_DIR/persist.tmux"
	log_hook
}
log_hook() {
	local text="$(tmuxp show-hooks -g session-created 2>/dev/null | sed -n 's/^session-created\(\[0\]\)* //p')"
	case "$text" in
		*restore.sh*\") ;;
		*) _ko "setup: the plugin's hook is installed (got '$text')"; return ;;
	esac
	: > "$WORK/hooks"
	tmuxp set-hook -g session-created "${text%\"}; echo '#{hook_session}' >> '$WORK/hooks'\""
}
unload_hook() {
	tmuxp set-hook -gu session-created
	tmuxp set -g @persist-auto-restore off
	tmuxp set -g @persist-marks ""
	tmuxp set -gu @persist-initialized   # the mark of older versions
	rm -f "$WORK/hooks"
}
_hooks_ended() { [ "$(wc -l < "$WORK/hooks")" -ge "$1" ]; }
wait_hooks() { poll_until 20 _hooks_ended "$1" || _ko "setup: $1 hooks have ended"; } # number
end_client() {
	outer kill-server 2>/dev/null
	poll_until 10 _no_client || _ko "the client is gone"
}
_no_client() { [ -z "$(tmuxp list-clients 2>/dev/null)" ]; }
