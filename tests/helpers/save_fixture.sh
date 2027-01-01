#!/usr/bin/env bash
#
# Sessions with known contents, hand-made snapshots, and saves, prunes and restores
# that can be held. Source this after test_helpers.sh and stand_ins.sh.

WORK=""          # everything of this file that is not in the persist dir
DIR=""           # the persist dir
FORMAT=together  # of new saves and of hand-made snapshots
PLAIN=""
RUN_STATUS=""    # exit code of the last finished run

# Sets a file's time to N seconds ago, or in the future if N is negative.
touch_seconds_ago() { # seconds file...
	local seconds="$1" when ts
	shift
	when=$(( $(date +%s) - seconds ))
	ts="$(date -r "$when" +%Y%m%d%H%M.%S 2>/dev/null)" || ts=""
	[ -n "$ts" ] && [ "$(date -r 0 +%s 2>/dev/null)" = 0 ] || ts="$(date -d "@$when" +%Y%m%d%H%M.%S)"
	[ -n "$ts" ] || { echo "touch_seconds_ago: no timestamp for $seconds" >&2; return 1; }
	touch -t "$ts" "$@"
}

file_seconds_ago() { # file
	local now="$(date +%s)" time
	time="$(stat -c %Y "$1" 2>/dev/null)" || time="$(stat -f %m "$1")"
	echo $((now - time))
}
assert_recent() { # label file...
	local label="$1" file; shift
	for file in "$@"; do
		[ -e "$file" ] && [ "$(file_seconds_ago "$file")" -lt 300 ] && continue
		_ko "$label (not recent: ${file##*/})"
		return
	done
	_ok "$label"
}

# --- guards: nothing is deleted or killed that is not proved to be this test's own ---

# Ends the test file at once, and deletes nothing.
stop_file() { # reason
	echo "  FAIL - stopped: $1" >&2
	[ "$BASH_SUBSHELL" = 0 ] || { kill -TERM $$; exit 1; }
	trap - EXIT
	case "$TEST_SOCKET" in persist-test-[0-9]*) tmuxp kill-server 2>/dev/null ;; esac
	exit 1
}
# A folder of this user that a test made with mktemp, or "persist" in one.
is_test_folder() { # folder
	case "$1" in /*) ;; *) return 1 ;; esac
	[ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || return 1
	case "${1##*/}" in
		persist-test.??????|persist-work.??????|pw.??????) ;;
		persist) case "${1%/*}" in */pw.??????) is_test_folder "${1%/*}" ;; *) return 1 ;; esac ;;
		*) return 1 ;;
	esac
}
# Sets $made_folder. bash 3.2 stays where it is at "cd" with an empty argument, so the
# result of mktemp is checked first.
make_test_folder() { # persist-test|persist-work
	local made
	made="$(mktemp -d "${TMPDIR:-/tmp}/$1.XXXXXX")" && is_test_folder "$made" || stop_file "mktemp made no folder: '$made'"
	made_folder="$(cd "$made" && pwd -P)" && is_test_folder "$made_folder" || stop_file "no folder of this test: '$made_folder'"
}
check_folders() {
	is_test_folder "$WORK" || stop_file "no work folder of this test: '$WORK'"
	is_test_folder "$DIR" && is_test_folder "$TEST_PERSIST_DIR" || stop_file "no persist dir of this test: '$DIR'"
	case "$DIR/" in "$TEST_PERSIST_DIR"/*) ;; *) stop_file "'$DIR' is not in '$TEST_PERSIST_DIR'" ;; esac
}
# With an empty TMUX the plugin would use the user's own server.
check_server() {
	[ -n "$TEST_SOCKET" ] || stop_file "no test server"
	case "$PLUGIN_TMUX" in /*/"$TEST_SOCKET",[0-9]*) ;; *) stop_file "not the test server: '$PLUGIN_TMUX'" ;; esac
}
# Deletes a file or folder inside the two folders of this test, if it exists.
remove_own() { # path
	check_folders
	case "$1" in
		*/../*|*/..|*/.|*/) stop_file "not a plain path: '$1'" ;;
		"$WORK"/*|"$DIR"/*) ;;
		*) stop_file "not in a folder of this test: '$1'" ;;
	esac
	if [ -L "$1" ]; then rm -f "$1"; elif [ -e "$1" ]; then rm -r "$1"; fi
}
# A number from a file or variable can belong to another program by now. The shell
# itself knows which of its jobs still run.
is_own_job() { # pid
	local pid
	for pid in $(jobs -rp); do [ "$pid" != "$1" ] || return 0; done
	return 1
}

# A stopped test leaves no process, server or folder behind.
trap_stops() { # clean-up function
	trap "$1" EXIT
	trap 'exit 129' HUP
	trap 'exit 130' INT
	trap 'exit 143' TERM
}
fixture_setup() {
	trap_stops fixture_teardown
	make_test_folder persist-work
	WORK="$made_folder"
	mkdir "$WORK/expected" "$WORK/runs" || stop_file "cannot make folders in $WORK"
	si_setup "$WORK/si"
	setup
	DIR="$TEST_PERSIST_DIR"
	check_folders
	tmuxp set -g default-shell /bin/sh
	tmuxp set -g @persist-save-on-exit off
	tmuxp set -g automatic-rename off
	# The sandbox of some machines blocks ps.
	ps -p $$ >/dev/null 2>&1 || tmuxp set -g @persist-save-command-strategy pgrep
	tmuxp run-shell "echo \$TMUX > '$WORK/tmux'"
	PLUGIN_TMUX="$(cat "$WORK/tmux")"
	check_server

	cat > "$WORK/call" <<EOF
#!/usr/bin/env bash
CURRENT_DIR="$PLUGIN_DIR/scripts"
source "\$CURRENT_DIR/variables.sh"
source "\$CURRENT_DIR/helpers.sh"
prune() { read_retention && prune_all_old_backups; }
"\$@"
EOF
	cat > "$WORK/call-state" <<EOF
#!/usr/bin/env bash
CURRENT_DIR="$PLUGIN_DIR/scripts"
source "\$CURRENT_DIR/variables.sh"
source "\$CURRENT_DIR/helpers.sh"
source "\$CURRENT_DIR/state_helpers.sh"
"\$@"
EOF
	# Stands for a restore: reads the latest snapshot, claims the session, waits.
	cat > "$WORK/restore.sh" <<EOF
#!/usr/bin/env bash
name="\$1" out="\$2"
CURRENT_DIR="$PLUGIN_DIR/scripts"
source "\$CURRENT_DIR/variables.sh"
source "\$CURRENT_DIR/helpers.sh"
snapshot_last "\$name" > "\$out.read" 2>/dev/null
tmux set-option -t "\$name:" @persist-session "restoring-\$\$-\$(date +%s)"
: > "\$out.ready"
i=0
while [ ! -e "\$out.go" ] && [ "\$i" -lt 1200 ] && kill -0 $$ 2>/dev/null; do sleep 0.05; i=\$((i + 1)); done
EOF
	chmod +x "$WORK/call" "$WORK/call-state" "$WORK/restore.sh"
}

fixture_teardown() {
	local pid
	for pid in $(jobs -rp); do end_process "$pid"; done
	[ -z "$SI_DIR" ] || ( si_reset )   # which can end its shell
	[ -z "$TEST_PERSIST_DIR" ] || is_test_folder "$TEST_PERSIST_DIR" || stop_file "no persist dir of this test: '$TEST_PERSIST_DIR'"
	[ -z "$WORK" ] || is_test_folder "$WORK" || stop_file "no work folder of this test: '$WORK'"
	teardown
	if [ -n "$WORK" ]; then
		rm -r "$WORK"
		WORK="" SI_DIR=""
	fi
	trap - EXIT
}

# Kills a job of this shell and everything it started.
end_process() { # pid
	is_own_job "$1" && _end_tree "$1"
}
# Each process is stopped first. So it starts nothing more, and the numbers of its
# children stay theirs.
_end_tree() { # pid
	local child
	kill -STOP "$1" 2>/dev/null || return 0
	for child in $(pgrep -P "$1"); do _end_tree "$child"; done
	kill -KILL "$1" 2>/dev/null
}

# --- sessions ---

# A pane shows "OWN_<session>_<window>_<pane>" and runs "sleep <number>". A save drops
# trailing lines that are equal by their letters, so every text ends with a line "end".
_next_command=71000
_pane_command() { # session window pane
	_next_command=$((_next_command + 1))
	printf '%s.%s\tOWN_%s_%s_%s\tsleep %s\n' "$2" "$3" "$1" "$2" "$3" "$_next_command" >> "$WORK/expected/$1.panes"
	pane_command="echo OWN_$1_$2_$3; echo end; sleep $_next_command; :"
}
_pane_ready() { tmuxp capture-pane -p -t "$1" 2>/dev/null | grep -q '^end'; }

# Window names are "win<index>".
fixture_session() { # session
	: > "$WORK/expected/$1.panes"
	printf '0\twin0\n' > "$WORK/expected/$1.windows"
	_pane_command "$1" 0 0
	tmuxp new-session -d -s "$1" -n win0 -x 80 -y 24 "$pane_command"
	poll_until 10 _pane_ready "$1:0.0"
	tmuxp kill-session -t _bootstrap 2>/dev/null
}
fixture_window() { # session window
	printf '%s\twin%s\n' "$2" "$2" >> "$WORK/expected/$1.windows"
	_pane_command "$1" "$2" 0
	tmuxp new-window -d -t "$1:$2" -n "win$2" "$pane_command"
	poll_until 10 _pane_ready "$1:$2.0"
}
fixture_pane() { # session window pane
	_pane_command "$1" "$2" "$3"
	tmuxp split-window -d -t "$1:$2" "$pane_command"
	poll_until 10 _pane_ready "$1:$2.$3"
}
# The pane keeps its place, and gets a new process.
replace_pane() { # session window pane
	grep -v "^$2\.$3	" "$WORK/expected/$1.panes" > "$WORK/expected/new"
	mv "$WORK/expected/new" "$WORK/expected/$1.panes"
	_pane_command "$1" "$2" "$3"
	tmuxp respawn-pane -k -t "$1:$2.$3" "$pane_command"
	poll_until 10 _pane_ready "$1:$2.$3"
}

_shows() { tmuxp capture-pane -p -t "$1" -S -500 | grep -qx "$2"; }
say() { # target text
	tmuxp send-keys -t "$1" "$2" Enter
	tmuxp send-keys -t "$1" end Enter
	poll_until 10 _shows "$1" "$2" || _ko "setup: $1 does not show $2"
}

# A text that was not used before, with letters only.
_words=0
new_word() { # prefix; sets $word
	_words=$((_words + 1))
	word="$1_$(printf '%d' "$_words" | tr 0-9 a-j)"
}

set_state() { tmuxp set-option -t "$1:" @persist-session "$2"; } # session value
state_of()  { tmuxp show-options -qv -t "$1:" @persist-session; } # session

# --- snapshots ---

session_snapshots() { ( cd "$DIR" && ls -A 2>/dev/null | grep -E "^$1_[0-9]{8}T[0-9]{6}\.(tgz|txt)$" ); } # session
all_files() { ( cd "$DIR" && ls -A ); }
contents_file() { echo "${1%.*}_pane_contents.tgz"; } # snapshot file
# The snapshot file, and its contents file in the separate format.
files_of() { # snapshot name
	echo "$DIR/$1"
	case "$1" in *.txt) echo "$DIR/$(contents_file "$1")" ;; esac
}
last_of()  { readlink "$DIR/$1_last"; } # session
checksums() { local file; for file in "$@"; do echo "${file##*/} $( { cksum < "$file"; } 2>/dev/null)"; done; } # file...
snapshot_checksums() { local IFS=$'\n'; checksums $(files_of "$1"); } # snapshot name

# Prints the text saved for a pane.
saved_text() { # snapshot name, pane "<session>:<window>.<pane>"
	local file="$DIR/$1"
	case "$1" in *.txt) file="$(contents_file "$file")" ;; esac
	tar xzOf "$file" "./pane_contents/pane-$2" 2>/dev/null
}
last_text()   { saved_text "$(last_of "$1")" "$1:0.0"; } # session
last_layout() { # session
	case "$(last_of "$1")" in
		*.txt) cat "$DIR/$1_last" 2>/dev/null ;;
		*) tar xzOf "$DIR/$1_last" ./layout 2>/dev/null ;;
	esac
}
unpack_for_test() { # snapshot file, folder
	remove_own "$2"
	mkdir -p "$2"
	case "$1" in
		*.txt) cp "$1" "$2/layout" 2>/dev/null && tar xzf "$(contents_file "$1")" -C "$2" 2>/dev/null ;;
		*) tar xzf "$1" -C "$2" 2>/dev/null ;;
	esac
}

# Says what is wrong with a snapshot of a fixture session. Nothing if all is right.
snapshot_fault() { # file session
	local folder="$WORK/unpacked" expected="$WORK/expected/$2" got want pane marker file
	unpack_for_test "$1" "$folder" || { echo "can't be unpacked"; return; }
	got="$(awk -F'\t' -v OFS='\t' '$1 == "pane" { print $2, $3 "." $6, $11 }' "$folder/layout" 2>/dev/null | sort)"
	want="$(awk -F'\t' -v OFS='\t' -v s="$2" '{ print s, $1, ":" $3 }' "$expected.panes" | sort)"
	[ "$got" = "$want" ] || { echo "panes: $got"; return; }
	got="$(awk -F'\t' -v OFS='\t' '$1 == "window" { print $2, $3, $4 }' "$folder/layout" 2>/dev/null | sort)"
	want="$(awk -F'\t' -v OFS='\t' -v s="$2" '{ print s, $1, ":" $2 }' "$expected.windows" | sort)"
	[ "$got" = "$want" ] || { echo "windows: $got"; return; }
	got="$(ls "$folder/pane_contents" 2>/dev/null | sort)"
	want="$(awk -F'\t' -v s="$2" '{ print "pane-" s ":" $1 }' "$expected.panes" | sort)"
	[ "$got" = "$want" ] || { echo "content files: $got"; return; }
	while IFS=$'\t' read -r pane marker _; do
		file="$folder/pane_contents/pane-$2:$pane"
		[ "$(grep -o 'OWN_[A-Za-z0-9_.-]*' "$file" | sort -u)" = "$marker" ] || { echo "text of $pane: $(head -3 "$file")"; return; }
	done < "$expected.panes"
}
assert_complete() { # file session label
	local fault="$(snapshot_fault "$1" "$2")"
	[ -z "$fault" ] && _ok "$3" || _ko "$3 (${1##*/}: $fault)"
}
# Every snapshot file of these sessions, and what their links name.
assert_all_complete() { # label session...
	local label="$1" session name fault faults=""; shift
	for session in "$@"; do
		for name in $(session_snapshots "$session") "$(last_of "$session")"; do
			fault="$(snapshot_fault "$DIR/$name" "$session")"
			[ -z "$fault" ] || faults="$faults; $name: $fault"
		done
		[ -n "$(last_of "$session")" ] || faults="$faults; $session has no link"
	done
	[ -z "$faults" ] && _ok "$label" || _ko "$label (${faults#; })"
}
assert_last_complete() { assert_complete "$DIR/$(last_of "$1")" "$1" "$2"; } # session label

# A complete snapshot of a fixture session, in $FORMAT, with one more line of text.
# Sets $made to its name.
make_snapshot() { # session time-in-name text [seconds ago]
	local folder="$WORK/made" pane marker command index name
	remove_own "$folder"
	mkdir -p "$folder/pane_contents"
	while IFS=$'\t' read -r pane marker command; do
		printf 'pane\t%s\t%s\t1\t:*\t%s\ttitle\t:/tmp\t1\tsh\t:%s\n' "$1" "${pane%.*}" "${pane#*.}" "$command" >> "$folder/layout"
		printf '%s\nend\n%s\n' "$marker" "$3" > "$folder/pane_contents/pane-$1:$pane"
	done < "$WORK/expected/$1.panes"
	while IFS=$'\t' read -r index name; do
		printf 'window\t%s\t%s\t:%s\t1\t:*\tlayout\toff\n' "$1" "$index" "$name" >> "$folder/layout"
	done < "$WORK/expected/$1.windows"
	if [ "$FORMAT" = separate ]; then
		made="$1_$2.txt"
		cp "$folder/layout" "$DIR/$made"
		tar czf "$DIR/$(contents_file "$made")" -C "$folder" ./pane_contents
	else
		made="$1_$2.tgz"
		tar czf "$DIR/$made" -C "$folder" ./layout ./pane_contents
	fi
	[ -z "$4" ] || age_snapshot "$made" "$4"
}
# Cuts the archive of a snapshot short.
damage_snapshot() { # snapshot name
	local file="$DIR/$1"
	case "$1" in *.txt) file="$(contents_file "$file")" ;; esac
	head -c 100 "$file" > "$WORK/cut"
	cat "$WORK/cut" > "$file"
}
age_snapshot() { local IFS=$'\n'; touch_seconds_ago "$2" $(files_of "$1"); } # snapshot name, seconds
# Sessions whose file names begin like a snapshot of alpha, or like a work folder. tmux
# 3.2 turns the dot into "_", later versions keep it.
CONFUSING_NAMES="alpha_20000101T000000.x alpha_20990101T000000.x alpha_20000101T000000.tgz alpha_20000101T000000.txt .save.x"
# Lets make_snapshot and snapshot_fault use the panes of another session for this one.
borrow_panes() { local name; for name in panes windows; do cp "$WORK/expected/$1.$name" "$WORK/expected/$2.$name"; done; } # from to
delete_snapshot() { check_folders; local IFS=$'\n'; rm -f $(files_of "$1"); } # snapshot name
# As the user's own job does it: by rename, and with another hash.
point_last() { # session snapshot-name
	ln -s "$2" "$WORK/new_last"
	mv -f "$WORK/new_last" "$DIR/$1_last"
	echo "hash of $2" > "$DIR/$1_last.hash"
}

use_format() { FORMAT="$1"; tmuxp set -g @persist-snapshot-format "$1"; }
empty_persist_dir() {
	local file
	check_folders
	for file in "$DIR"/* "$DIR"/.[!.]*; do
		case "$file" in */.ctrl-*) ;; *) remove_own "$file" ;; esac
	done
}

# --- runs ---

# Starts a command that finds the stand-ins. Sets $started; its stderr is in
# $WORK/runs/<run>.err. Descriptor 9 tells when its last child has ended.
start_run() { # run command...
	local run="$1" out="$WORK/runs/$1"; shift
	check_folders
	check_server
	rm -f "$out".*
	mkfifo "$out.alive"
	cat "$out.alive" > /dev/null &
	echo $! > "$out.reader"
	(
		export TMUX="$PLUGIN_TMUX"
		[ -n "$PLAIN" ] && exec "$@"
		si_exec "$run" "$@"
	) > "$out.out" 2> "$out.err" 9> "$out.alive" &
	started=$!
	echo "$started" > "$out.pid"
}
_ended() { ! kill -0 "$1" 2>/dev/null; }
_wait_for_end() { # pid seconds
	local start=$SECONDS
	while ! _ended "$1"; do
		sleep 0.02
		[ $((SECONDS - start)) -le "$2" ] || return 1
	done
}
# Waits for the end of a job of this shell, and kills it after a minute. Returns its
# exit code.
finish_process() { # pid label
	if is_own_job "$1" && ! _wait_for_end "$1" 60 && is_own_job "$1"; then
		_ko "$2 does not end"
		end_process "$1"
	fi
	wait "$1" 2>/dev/null
}
# A second call for the same run does nothing.
finish_run() { # run
	local file="$WORK/runs/$1.pid"
	[ -e "$file" ] || return 0
	finish_process "$(cat "$file")" "run $1"
	RUN_STATUS=$?
	rm -f "$file"
}
# Waits until the children of a killed run have ended too.
finish_children() { # run
	_wait_for_end "$(cat "$WORK/runs/$1.reader")" 30 || _ko "children of run $1 do not end"
}
_kill_job() { # pid
	! is_own_job "$1" || kill -KILL "$1"
	wait "$1" 2>/dev/null
}
kill_run() { # run
	local file="$WORK/runs/$1.pid"
	[ -e "$file" ] || return 0
	_kill_job "$(cat "$file")"
	rm -f "$file"
}
# Waits until the last started run is held at a gate.
held_at() { si_wait "$1" "$started"; } # gate
next_gate() { si_next "$@" "$started"; } # old new run before|after pattern
run() { start_run "$@"; finish_run "$1"; } # run command...
# The same with the real tools only, which is faster.
plain_run() { PLAIN=yes; start_run "$@"; PLAIN=""; finish_run "$1"; } # run command...
run_errors() { cat "$WORK/runs/$1.err"; }
run_output() { cat "$WORK/runs/$1.out"; }

SAVE="$PLUGIN_DIR/scripts/save.sh"
start_prune() { start_run "$1" "$WORK/call" prune; } # run
run_prune()   { start_prune "$1"; finish_run "$1"; } # run
# The text of each message that a run wanted to show, without the spinner's.
run_messages() { # run
	si_log "$1" | grep 'display-message' | grep -v -e ' -p ' -e 'Saving\.\.\.'
}

# --- the stand-in restore. It runs without the other stand-ins. ---
RESTORE_PID=""
start_restore() { # session
	check_folders
	check_server
	rm -f "$WORK"/restore.out.*
	TMUX="$PLUGIN_TMUX" "$WORK/restore.sh" "$1" "$WORK/restore.out" >/dev/null 2>&1 &
	RESTORE_PID=$!
	poll_until 10 test -e "$WORK/restore.out.ready" || _ko "setup: the restore did not start"
}
restore_read() { basename "$(cat "$WORK/restore.out.read")"; }
end_restore() { : > "$WORK/restore.out.go"; finish_process "$RESTORE_PID" "the restore"; RESTORE_PID=""; }
kill_restore() { _kill_job "$RESTORE_PID"; RESTORE_PID=""; }

# Snapshot names have a resolution of one second.
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.05; done; }

# The number of a process that has ended.
ended_process() { sh -c 'echo $$'; }

# --- one case ---

# Empties everything that an earlier case left.
new_case() {
	si_reset
	empty_persist_dir
	local session
	for session in "$@"; do set_state "$session" ""; done
}

# --- a save held between two steps ---
# The places, in order:
#   captured  after the text of the first pane was captured
#   archive   before the archive is made
#   refresh   after publishing, before the time of the old latest snapshot is refreshed
#   state     before the state is read for the last time
#   answer    the same call, before its answer is used
#   compare   before the link is read for the last time
#   switch    before the link is moved
#   switched  after it
#   contents  after the contents file got its final name, in the separate format
#   linked    after the layout got its final name; for a session without a snapshot
held_place=""
_arm_place() { # place
	local extension=tgz
	[ "$FORMAT" = separate ] && extension=txt
	case "$1" in
		captured) place_rule=(after 'tmux capture-pane -epJ*') ;;
		archive)  place_rule=(before 'tar c*') ;;
		refresh)  place_rule=(before "touch -c*${old%.*}*") ;;
		state)    place_rule=(before 'tmux *@persist-session*') ;;
		answer)   place_rule=(after 'tmux *@persist-session*') ;;
		compare)  place_rule=(before 'readlink *alpha_last') ;;
		switch)   place_rule=(before 'mv *alpha_last') ;;
		switched) place_rule=(after 'mv *alpha_last') ;;
		contents) place_rule=(after 'ln *alpha_????????T??????_pane_contents.tgz') ;;
		linked)   place_rule=(after "ln *alpha_????????T??????.$extension") ;;
	esac
}
# Starts a save of alpha as run A, in a case that set $old, and holds it.
hold_save() { # place [save arguments...]
	local target="$1" place path; shift
	[ "$#" -gt 0 ] || set -- quiet alpha
	case "$target" in
		captured|archive|contents|refresh|linked) path="$target" ;;
		compare) path="refresh answer compare" ;;
		*) path="refresh $target" ;;
	esac
	held_place=""
	for place in $path; do
		_arm_place "$place"
		if [ -z "$held_place" ]; then
			si_hold "$place" A "${place_rule[@]}"
			start_run A "$SAVE" "$@"
			held_at "$place" || return 1
		else
			next_gate "$held_place" "$place" A "${place_rule[@]}" || return 1
		fi
		held_place="$place"
	done
}
release_save() { si_go "$held_place"; finish_run A; }

# An old latest snapshot, 9 days old, and a new text that is not saved yet.
old_snapshot_case() {
	new_case alpha
	make_snapshot alpha 20200101T000000 old 777600
	old="$made"
	point_last alpha "$old"
	new_word first
	first="$word"
	say alpha:0.0 "$first"
}
say_second() { new_word second; second="$word"; say alpha:0.0 "$second"; }
# What the held save has published.
own_snapshot() { session_snapshots alpha | grep -v '^alpha_2020' | tail -1; }
# Notes every file that run A points the link at.
watch_switches() {
	printf '%s\n' "\"\$SI_REAL_readlink\" '$DIR/alpha_last' >> '$WORK/switches'" > "$WORK/note-switch"
	rm -f "$WORK/switches"
	si_act A after 'mv *alpha_last' "$WORK/note-switch"
}
switched_to() { grep -qxF "$1" "$WORK/switches" 2>/dev/null; } # snapshot name

# First check of every file that uses assert_complete: the whole command is saved.
assert_fixture_is_saved() { # session
	run check "$SAVE" quiet "$1"
	assert_contains "$(last_layout "$1")" ":$(head -1 "$WORK/expected/$1.panes" | cut -f3)" "fixture: the command is saved with its argument"
	assert_last_complete "$1" "fixture: a save is complete"
}
