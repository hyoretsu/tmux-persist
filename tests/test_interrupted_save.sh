#!/usr/bin/env bash
# A save cut short, usually because the tmux server is shutting down, must keep the
# previous snapshots: an incomplete layout never replaces "last" or its hash.

source "$(dirname "$0")/helpers/test_helpers.sh"

# A stand-in for tmux, found first in $PATH by the plugin's scripts only. At the
# first call matching the pattern in "armed" (a leading -u not counted) it runs
# "action"; if that creates "dead", this call and all later ones fail like they do
# without a server. While the file "calls" exists, it gets every call.
# The stand-in calls everything by full path, and never another stand-in.
new_test_folder BIN_DIR
cat > "$BIN_DIR/tmux" <<STUB
#!/bin/bash
[ -z "\$SI_ACTIVE" ] || { echo "\$*" >> "$BIN_DIR/recursion"; exit 97; }
export SI_ACTIVE=1
shopt -s extglob
call="\$*"
[ "\$1" = -u ] && call="\${call#-u }"
if [ -e "$BIN_DIR/armed" ]; then
	pattern="\$(<"$BIN_DIR/armed")"
	if [[ "\$call" == \$pattern ]]; then
		/bin/rm -f "$BIN_DIR/armed"
		tmux() { SI_ACTIVE= "$TEST_TMUX" "\$@"; }   # it may start a server
		source "$BIN_DIR/action"
	fi
fi
[ ! -e "$BIN_DIR/calls" ] || echo "\$call" >> "$BIN_DIR/calls"
if [ -e "$BIN_DIR/dead" ]; then
	echo "no server running" >&2
	exit 1
fi
exec "$TEST_TMUX" "\$@"
STUB
chmod +x "$BIN_DIR/tmux"

arm()   { printf '%s' "$1" > "$BIN_DIR/armed"; printf '%s\n' "$2" > "$BIN_DIR/action"; }
fired() { [ ! -e "$BIN_DIR/armed" ] && _ok "$1: interrupted as planned" || _ko "$1: interrupted as planned"; }
die=': > "'"$BIN_DIR"'/dead"'
# This call fails, the server lives on. With "again", so does every later such call.
fail='exit 1'
again='printf %s "$pattern" > "'"$BIN_DIR"'/armed"'

old_path="$PATH"
export PATH="$BIN_DIR:$PATH"
setup
PATH="$old_path"
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g automatic-rename off

# Every file, link target and content in the persist dir.
state() {
	( cd "$TEST_PERSIST_DIR" && for f in *; do
		echo "$f $(readlink "$f") $([ -f "$f" ] && cksum < "$f")"
	done )
}
assert_unchanged() { # state-before label [session whose files may change]
	local now="$(state | \grep -v "^${3:-/}_")"
	[ "$1" = "$now" ] && _ok "$2" || { _ko "$2"; diff <(echo "$1") <(echo "$now"); }
}
layout()    { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
count()     { layout "$1" | \grep -c "^$2"; }
snapshots() { ls "$TEST_PERSIST_DIR" | \grep -c "^$1_.*tgz$"; }
has_text()  { pane_text "$1" | \grep -q "^$2"; }
contents()  { tar xzOf "$TEST_PERSIST_DIR/$1_last" "./pane_contents/pane-$1:$2" 2>/dev/null; }
# The target of a session in a pattern: its name or its id.
target()    { echo "@($1|$(tmuxp list-sessions -F '#{session_name} #{session_id}' | sed -n "s/^$1 //p")):"; }
pane_id()   { tmuxp list-panes -s -t "${1%%:*}:" -F '#{window_index}.#{pane_index} #{pane_id}' | sed -n "s/^${1#*:} //p"; }
show()      { tmuxp send-keys -t "$1" "echo $2" Enter; poll_until 10 has_text "$1" "$2"; }
# Snapshot names have a resolution of one second.
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done; }

tmuxp new-session -d -s 2
tmuxp new-session -d -s work -x 100 -y 40
tmuxp split-window -d -t work:
tmuxp new-window -d -t work:
tmuxp new-window -d -t work:2
tmuxp split-window -d -t work:2
tmuxp new-session -d -s work-b -t work
tmuxp new-session -d -s zz
work="$(target work)"
work_b="$(target work-b)"
show work: BEFORE
show work:0.1 BEFORE   # only panes with output are captured
show zz: BEFORE_ZZ
save all
assert_eq "$(count work pane) $(count work window)" "5 3" "first save: every pane and window"
assert_eq "$(count work-b grouped_session)" "1" "first save: grouped session"

# --- the server goes away at different points of "save all" ---
round=0
check_interrupted() { # label pattern action [save-argument]
	local before
	round=$((round + 1))
	show work: "CHANGED_$round"
	show zz: "CHANGED_ZZ_$round"
	before="$(state)"
	next_second
	arm "$2" "$3"
	save "${4:-all}"
	fired "$1"
	assert_unchanged "$before" "$1: nothing in the persist dir changed"
	rm -f "$BIN_DIR/dead"
}
check_interrupted "before the panes"          "list-panes -s -t $work -F pane*"    "$die"
check_interrupted "after some panes"          "list-panes -s -t $work -F pane*"    "tmux \"\$@\" | /usr/bin/head -2; $die"
check_interrupted "between panes and windows" "list-windows -t $work -F window*" "$die"
check_interrupted "after some windows"        "list-windows -t $work -F window*"   "tmux \"\$@\" | /usr/bin/head -1; $die"
check_interrupted "in the pane contents"      "capture-pane -epJ * -t $(pane_id work:0.1)" "$die"
check_interrupted "in the grouped sessions"   "list-windows -t $work_b -F #*"      "$die" work-b

# --- the next save is not mistaken for an unchanged one ---
before="$(snapshots work)"
next_second
save all
assert_eq "$(snapshots work)" "$((before + 1))" "next save writes a snapshot"
assert_eq "$(count work pane) $(count work window)" "5 3" "next save is complete"
next_second
save all
assert_eq "$(snapshots work)" "$((before + 1))" "unchanged save after it writes none"

# --- the session itself closes while it is being saved ---
tmuxp new-session -d -s gone
save gone
before="$(state)"
show gone: CHANGED_GONE
next_second
arm "list-windows -t $(target gone) -F window*" "tmux kill-session -t gone"
save gone
fired "session closes"
assert_unchanged "$before" "session closes: nothing in the persist dir changed"

# ... and another one takes its place, with the same name and shape
tmuxp new-session -d -s gone
show gone: IMPORTANT
next_second
save gone
before="$(state)"
next_second
arm "list-windows -t $(target gone) -F window*" "tmux \"\$@\"; tmux kill-session -t gone; tmux new-session -d -s gone; exit"
save gone
fired "session is replaced"
assert_unchanged "$before" "session is replaced: nothing in the persist dir changed"
tmuxp kill-session -t gone

# --- single calls that fail while the server and the session live on ---
check_call_fails() { # label pattern
	show work: "CALL_$((round += 1))"
	before="$(state)"
	next_second
	arm "$2" "$again; $fail"
	save work
	rm -f "$BIN_DIR/armed"
	assert_unchanged "$before" "$1 always fails: nothing in the persist dir changed"
	arm "$2" "$fail"
	save work
	fired "$1 fails once"
	assert_contains "$(contents work 0.0)" "CALL_$round" "$1 fails once: saved with its contents"
	assert_eq "$(count work pane) $(count work window)" "5 3" "$1 fails once: saved completely"
}
check_format_fails() { # format
	tmuxp set -g @persist-snapshot-format "$1"
	show work: "FORMAT_$1"
	before="$(state)"
	next_second
	arm 'show-option -gqv @persist-snapshot-format' "$fail"
	save work
	fired "the format ($1)"
	assert_unchanged "$before" "the format ($1) fails: nothing in the persist dir changed"
	tmuxp set -gu @persist-snapshot-format
}
check_format_fails separate
check_format_fails together
check_call_fails "the capture of a pane"      "capture-pane -epJ * -t $(pane_id work:0.0)"
# the text arrives, but what follows it in the same call doesn't
fail="tmux capture-pane -epJ -t $(pane_id work:0.0); exit 1" \
	check_call_fails "the cursor position"    "*-t $(pane_id work:0.0)*#{cursor_y}*"
check_call_fails "the list for the contents"  "list-panes -s -t $work -F #{pane_id}*#{history_size}*"
check_call_fails "the pane list"              "list-panes -s -t $work -F pane*"
check_call_fails "the window list"            "list-windows -t $work -F window*"

# --- the text of a pane can't be written down, or not be read again ---
# The save keeps the text in the file "capture" of its work folder. A folder in its place
# can't be opened as a file, like a new file on a full disk. It is made right before the
# panes are asked for their text, in every attempt or only in the first.
block="for folder in '$TEST_PERSIST_DIR'/.save.*/; do /bin/mkdir \"\$folder/capture\"; done"
fail="$block" check_call_fails "opening the file for the text" "list-panes -s -t $work -F #{pane_id}*#{history_size}*"

# Each program that reads the file gives an error, one after another, and only awk, which
# prints no text as it is, nothing before it. The others give the first line.
# Programs are found in $PATH, where these come first. Reads by name only: "< file" and
# builtins are not seen, so there must be at least one.
for tool in awk cat cut grep head sed tail tr; do
	cat > "$BIN_DIR/$tool" <<-STUB
	#!/bin/bash
	if [ -e "$BIN_DIR/reader" ] && [[ "\${@: -1}" == */capture ]]; then
		echo $tool >> "$BIN_DIR/readers"
		read -r number times < "$BIN_DIR/reader"
		if [ "\$number" = "\$(/usr/bin/wc -l < "$BIN_DIR/readers" | /usr/bin/tr -d ' ')" ]; then
			if [ "\$times" = always ]; then : > "$BIN_DIR/readers"; else /bin/rm -f "$BIN_DIR/reader"; fi
			[ $tool = awk ] || /usr/bin/head -1 "\${@: -1}"
			echo "$tool: Input/output error" >&2
			exit 1
		fi
	fi
	exec "$(type -P "$tool")" "\$@"
	STUB
	chmod +x "$BIN_DIR/$tool"
done
only="$(tmuxp new-session -d -P -F '#{session_id}' -s reads)"   # one pane, so that the readers can be counted
read_fails() { echo "$1 $2" > "$BIN_DIR/reader"; : > "$BIN_DIR/readers"; }
show reads: READS_0
save reads
show reads: READS_1
next_second
read_fails 0 once
save reads
readers=($(cat "$BIN_DIR/readers"))
[ "${#readers[@]}" -ge 1 ] && _ok "programs that read the text again: seen" || _ko "programs that read the text again: none seen, so the next rows test nothing"
for ((reader = 1; reader <= ${#readers[@]}; reader++)); do
	name="${readers[reader - 1]}"
	show reads: "READ_$reader"
	before="$(state)"
	next_second
	read_fails "$reader" always
	save reads
	assert_unchanged "$before" "reading the text again always fails ($name): nothing in the persist dir changed"
	next_second
	read_fails "$reader" once
	save reads
	assert_no_file "$BIN_DIR/reader" "reading the text again fails once ($name): failed as planned"
	assert_contains "$(contents reads 0.0)" "READ_$reader" "reading the text again fails once ($name): saved with its contents"
done
for tool in awk cat cut grep head sed tail tr; do rm -f "$BIN_DIR/$tool"; done
rm -f "$BIN_DIR/reader" "$BIN_DIR/readers"
tmuxp kill-session -t reads

# --- the disk is full: neither the text of a pane nor a note about that can be stored ---
# There is space again before the snapshot is made, so nothing else fails. The save keeps
# its notes in the file "failed_calls" of its work folder.
\grep -q failed_calls "$PLUGIN_DIR/scripts/save.sh" && _ok "full disk: the notes are where these rows expect them" ||
	_ko "full disk: the notes have another place, and the rows for \"open\" test nothing"
# For "write", every echo and printf of the save really gets a write error while the file
# "full" exists, if it writes to a file. Opening and creating files still works.
# Only the save itself reads this file, not the scripts that it starts. ($0 can't tell them
# apart: in bash 3.2 it is not the script yet.)
cat > "$BIN_DIR/env" <<ENV
unset BASH_ENV
full() {
	[ -e "$BIN_DIR/full" ] || { builtin "\$@"; return; }
	( trap '' XFSZ; ulimit -f 0; builtin "\$@" ) 2>/dev/null && return
	: > "$BIN_DIR/hit"
	return 1
}
echo() { full echo "\$@"; }
printf() { full printf "\$@"; }
ENV
# $how: open or write, $times: once or always, $then: closes, if in the same attempt there
# is space again and a later pane closes, so that its call fails as well.
cat > "$BIN_DIR/disk" <<ACTION
again() { builtin printf %s "\$pattern" > "$BIN_DIR/armed"; }
. "$BIN_DIR/mode"
space() {
	/bin/rm -f "$BIN_DIR/full"
	for folder in "$TEST_PERSIST_DIR"/.save.*/; do
		[ ! -L "\$folder/failed_calls" ] || /bin/rm -f "\$folder/failed_calls"
		[ ! -e "\$folder/failed_calls" ] || /bin/chmod 600 "\$folder/failed_calls"
	done
}
case "\$call" in
	capture-pane*"-t \$first")
		[ "\$times" = once ] || again
		[ "\$times" != once ] || { pattern="\$after"; again; }
		echo attempt >> "$BIN_DIR/attempts"
		if [ "\$how" = write ]; then
			: > "$BIN_DIR/full"
		else
			# It can't be opened, whether it is there or not, but it can be deleted.
			for folder in "$TEST_PERSIST_DIR"/.save.*/; do
				if [ -e "\$folder/failed_calls" ]; then
					/bin/chmod 000 "\$folder/failed_calls"
				else
					/bin/ln -s "$BIN_DIR/missing/file" "\$folder/failed_calls"
				fi
			done
		fi
		echo "No space left on device" >&2
		exit 1 ;;
	capture-pane*)
		again
		last="\$(tmux list-panes -s -t full: -F '#{pane_id}' | /usr/bin/tail -1)"
		if [ "\$then" = closes ] && [[ "\$call" == *"-t \$last" ]]; then
			space
			tmux kill-pane -t "\$last"
		fi ;;
	*)
		[ "\$times" = once ] || again
		space ;;
esac
ACTION
tmuxp new-session -d -s full -x 100 -y 50
for i in 1 2 3 4 5; do tmuxp split-window -d -t full:; tmuxp select-layout -t full: tiled > /dev/null; done
first="$(pane_id full:0.0)"
live_list="list-panes -s -t $(target full) -F #{pane_id}*#{session_id}*"
any_call="@(capture-pane -epJ *|$live_list)"
save_on_full_disk() { # how times [closes]
	round=$((round + 1))
	save full   # complete, or a second incomplete one would change nothing
	show full:0.0 "FULL_$round"
	before="$(state)"
	next_second
	printf 'how=%s times=%s then=%s first=%q after=%q\n' "$1" "$2" "${3:-nothing}" "$first" "$live_list" > "$BIN_DIR/mode"
	rm -f "$BIN_DIR/hit" "$BIN_DIR/attempts"
	: > "$BIN_DIR/calls"
	local pattern="$any_call"
	[ -n "$3" ] || pattern="@(capture-pane -epJ * -t $first|$live_list)"
	[ "$2" = always ] || pattern="capture-pane -epJ * -t $first"
	arm "$pattern" ". '$BIN_DIR/disk'"
	tmuxp run-shell "BASH_ENV='$BIN_DIR/env' '$PLUGIN_DIR/scripts/save.sh' full > '$BIN_DIR/said' 2>&1"
	rm -f "$BIN_DIR/armed" "$BIN_DIR/full"
	said="$(\grep -oE 'environment saved|not saved' "$BIN_DIR/calls" | sort -u | tr '\n' ' ')"
	rm -f "$BIN_DIR/calls"
	attempts="$(\grep -c attempt "$BIN_DIR/attempts" 2>/dev/null)"
}
for how in open write; do
	[ "$how" = open ] && label="full disk, the notes can't be opened" || label="full disk, the notes can't be written"
	save_on_full_disk "$how" once
	assert_eq "$attempts" 1 "$label, once: failed as planned"
	[ "$how" = open ] || assert_file "$BIN_DIR/hit" "$label, once: a write failed as planned"
	assert_contains "$(contents full 0.0)" "FULL_$round" "$label, once: saved with its contents"
	assert_eq "$said" "environment saved " "$label, once: the save says so"
	save_on_full_disk "$how" always
	assert_unchanged "$before" "$label, always: nothing in the persist dir changed"
	assert_eq "$said" "not saved " "$label, always: the save says so"
done
# The note about the pane that closes is no failure, and must not hide the one before it.
panes="$(tmuxp list-panes -s -t full: | wc -l)"
save_on_full_disk write always closes
assert_eq "$((panes - $(tmuxp list-panes -s -t full: | wc -l)))" "$attempts" "full disk, then a pane closes: one in each attempt"
assert_unchanged "$before" "full disk, then a pane closes, always: nothing in the persist dir changed"
assert_eq "$said" "not saved " "full disk, then a pane closes, always: the save says so"
rm -f "$BIN_DIR/env" "$BIN_DIR/disk" "$BIN_DIR/mode" "$BIN_DIR/said" "$BIN_DIR/hit" "$BIN_DIR/attempts"
tmuxp kill-session -t full

before="$(state)"
next_second
show work: GROUPS
arm 'list-sessions -F #{session_grouped}*' "$fail"
save work-b
fired "the list of groups"
assert_unchanged "$before" "the list of groups fails: a grouped session is not saved as another kind"
arm "list-windows -t $work_b -F #{window_flags}*" "$again; $fail"
save work-b
rm -f "$BIN_DIR/armed"
assert_unchanged "$before" "the windows of a grouped session fail: nothing in the persist dir changed"
# Of a grouped session, the last window (":2") and the active one (":1") are saved. One
# after another, each list of its windows fails, once. Then it is saved with both, or not
# at all, and the save says which.
group_line() { layout work-b | tr '\t' ' '; }
list_fails() { # number of the list
	: > "$BIN_DIR/lists"
	arm "list-windows -t $work_b *" "$again; echo >> '$BIN_DIR/lists'
		[ \"\$(/usr/bin/wc -l < '$BIN_DIR/lists' | /usr/bin/tr -d ' ')\" != $1 ] || { : > '$BIN_DIR/failed'; exit 1; }"
}
active=1 last=2
tmuxp select-window -t work-b:1
number=0 wrong=""
while [ "$number" -lt 20 ]; do
	number=$((number + 1))
	tmuxp select-window -t "work-b:$last"
	tmuxp select-window -t "work-b:$active"
	save work-b
	# The other way round, so that there is something new to save.
	swap="$active" active="$last" last="$swap"
	tmuxp select-window -t "work-b:$active"
	before="$(state)"
	next_second
	rm -f "$BIN_DIR/failed"
	list_fails "$number"
	: > "$BIN_DIR/calls"
	tmuxp run-shell "$PLUGIN_DIR/scripts/save.sh work-b"
	rm -f "$BIN_DIR/armed"
	said="$(\grep -oE 'environment saved|not saved|no session named' "$BIN_DIR/calls" | sort -u | tr '\n' ' ')"
	rm -f "$BIN_DIR/calls"
	[ -e "$BIN_DIR/failed" ] || break
	if [ "$said" = "not saved " ] || [ "$said" = "no session named " ]; then
		[ "$(state)" = "$before" ] || wrong="$wrong; list $number: not saved, but the files changed"
	elif [ "$said" != "environment saved " ] || [ "$(group_line)" != "grouped_session work-b work :$last :$active" ]; then
		wrong="$wrong; list $number: says '$said', and has '$(group_line)' instead of ':$last :$active'"
	fi
done
[ "$number" -gt 1 ] && _ok "a list of a grouped session's windows fails: as planned" || _ko "a list of a grouped session's windows fails: as planned"
assert_eq "$wrong" "" "a list of a grouped session's windows fails: both windows are saved, or nothing"
assert_eq "$(group_line)" "grouped_session work-b work :$last :$active" "no list fails: the last and the active window are saved"
rm -f "$BIN_DIR/failed" "$BIN_DIR/lists"

# A session that has only ever shown one window has no last one. That is no failure.
tmuxp new-session -d -s work-c -t work
save work-c
assert_eq "$(layout work-c | cut -f 1-4 | tr '\t' ' ')" "grouped_session work-c work :" "a grouped session without a last window is saved"
# Nor must the others stay unsaved because one can't be read, or closes at that moment.
show zz: OTHERS_1
show work:0.0 OTHERS_1
next_second
arm "list-windows -t $work_b -F #{window_flags}*" "$again; $fail"
save all
rm -f "$BIN_DIR/armed"
assert_contains "$(contents work 0.0)" "OTHERS_1" "the windows of a grouped session fail: its original is saved"
assert_contains "$(contents zz 0.0)" "OTHERS_1" "the windows of a grouped session fail: a session after it is saved"
show zz: OTHERS_2
show work:0.0 OTHERS_2
next_second
arm "list-windows -t $(target work-c) *" "tmux kill-session -t work-c"
save all
fired "a grouped session closes before its windows are read"
assert_contains "$(contents work 0.0)" "OTHERS_2" "a grouped session closes before its windows are read: its original is saved"
assert_contains "$(contents zz 0.0)" "OTHERS_2" "a grouped session closes before its windows are read: a session after it is saved"
save wor
assert_no_file "$TEST_PERSIST_DIR/wor_last" "the start of a session's name is not its name"

# something writes the layout of a session called "other" to the save's work folder
before="$(state)"
next_second
printf 'pane\tother\t0\t1\t:*\t0\tt\t:/tmp\t1\tsh\t:\nwindow\tother\t0\t:sh\t1\t:*\tx\t:\n' > "$BIN_DIR/foreign"
arm 'capture-pane -epJ *' "$again; for staged in '$TEST_PERSIST_DIR'/.save.*/layout; do [ -s \"\$staged\" ] && /bin/cat '$BIN_DIR/foreign' > \"\$staged\" && echo \"\$staged\" >> '$BIN_DIR/injected'; done"
save work
rm -f "$BIN_DIR/armed" "$BIN_DIR/foreign"
assert_file "$BIN_DIR/injected" "the staged layout is of another session: it was replaced during the save"
assert_eq "$(find "$TEST_PERSIST_DIR" -name '.save.*')" "" "the staged layout is of another session: no work folder is left"
assert_unchanged "$before" "the staged layout is of another session: nothing in the persist dir changed"

# without the folder's name, nothing may go to the default one
socket="$(tmuxp display-message -p -t work: '#{socket_path}')"
[ -S "$socket" ] || { echo "no test server" >&2; exit 1; }   # or $TMUX would mean the default one
save_outside() { env -u XDG_DATA_HOME HOME="$BIN_DIR/home" PATH="$BIN_DIR:$PATH" TMUX="$socket,1,0" "$PLUGIN_DIR/scripts/save.sh" "$@" 2>/dev/null; }
mkdir "$BIN_DIR/home"
arm 'show-option -gqv @persist-dir' "$fail"
save_outside quiet work
fired "the folder option"
assert_eq "$(find "$BIN_DIR/home" -name '*_last')" "" "the folder option fails: nothing is saved elsewhere"
rm -r "${BIN_DIR:?}/home"

# --- a session that never stops changing is saved all the same ---
tmuxp new-session -d -s busy
show busy: BUSY_MARK
arm "list-windows -t $(target busy) -F window*" "$again; tmux new-window -d -t busy:"
save busy
rm -f "$BIN_DIR/armed"
assert_contains "$(contents busy 0.0)" "BUSY_MARK" "windows open all the time: saved with its contents"
[ "$(count busy pane)" -gt 1 ] && _ok "windows open all the time: saved with the new ones" || _ko "windows open all the time: saved with the new ones"
for i in 1 2 3; do tmuxp split-window -d -t busy:0; tmuxp select-layout -t busy:0 tiled >/dev/null; done
for pane in $(tmuxp list-panes -s -t busy: -F "#{pane_id}"); do show "$pane" BUSY_AGAIN; done
next_second
last_pane='$(tmux list-panes -s -t busy: -F "#{pane_id}" | /usr/bin/tail -1)'
arm 'capture-pane -epJ *' "$again; [ \"\${@: -1}\" != \"$last_pane\" ] || tmux kill-pane -t \"$last_pane\""
panes="$(tmuxp list-panes -s -t busy: | wc -l)"
save busy
rm -f "$BIN_DIR/armed"
assert_eq "$(readlink "$TEST_PERSIST_DIR/busy_last" | \grep -c "$(date +%Y)")" "1" "panes close all the time: has a snapshot"
assert_eq "$((panes - $(tmuxp list-panes -s -t busy: | wc -l)))" "3" "panes close all the time: one in each attempt"
[ "$(snapshots busy)" -eq 2 ] && _ok "panes close all the time: saved" || _ko "panes close all the time: saved"
tmuxp kill-session -t busy

# --- a pane replaced by another one at the same place: layout and contents agree ---
tmuxp new-session -d -s swap
tmuxp split-window -d -t swap:
mkdir "$BIN_DIR/elsewhere"
arm "list-windows -t $(target swap) -F window*" "tmux kill-pane -t swap:0.1; tmux split-window -d -t swap: -c '$BIN_DIR/elsewhere'"
save swap
fired "pane is replaced"
assert_contains "$(layout swap | \grep '^pane' | tail -1)" "elsewhere" "pane is replaced: saved as it is afterwards"
tmuxp kill-session -t swap
rmdir "$BIN_DIR/elsewhere"

# --- fewer panes than before is not an interrupted save ---
tmuxp kill-window -t work:2
next_second
save work
assert_eq "$(count work pane) $(count work window)" "3 2" "closed panes and windows are saved as such"

# --- a pane that closes during the save: saved as it is afterwards ---
next_second
arm "list-windows -t $work -F window*" "tmux kill-pane -t work:0.1"
save work
fired "pane closes"
assert_eq "$(count work pane) $(count work window)" "2 2" "pane closes: saved without it"

# --- names that mean something else as a target ---
next_second   # "recent" becomes the current session, the one a bare "2" is looked up in
tmuxp new-session -d -s recent
tmuxp new-window -d -t recent:2
save 2
assert_eq "$(count 2 pane) $(count 2 window)" "1 1" "session named like a window: saved with its own panes"
dotted="$(tmuxp new-session -d -P -F '#{session_name}' -s a.b)"   # "a_b"
save all
assert_eq "$(count "$dotted" pane) $(count "$dotted" window)" "1 1" "session '$dotted' is saved with its pane"

# --- retention: without a server the user's settings read as their defaults ---
tmuxp set -g @persist-delete-backup-after 365
old="$TEST_PERSIST_DIR/zz_20200101T000000.tgz"
: > "$old"
touch_days_ago 30 "$old"
arm 'show-option -gqv @persist-delete-backup-after' "$die"
save zz
fired "pruning"
assert_file "$old" "pruning: no snapshot is deleted without the user's setting"
rm -f "$BIN_DIR/dead"
arm 'show-option -gqv @persist-delete-backup-after' "$fail"
save zz
fired "reading the retention"
assert_file "$old" "pruning: no snapshot is deleted if only reading the setting fails"
save zz
assert_file "$old" "pruning: the user's setting keeps the snapshot"
tmuxp set -g @persist-delete-backup-after 7
save zz
assert_no_file "$old" "pruning: old snapshots are still deleted"

# a run that saved nothing deletes nothing
: > "$old"
touch_days_ago 30 "$old"
save missing
assert_file "$old" "pruning: saving a missing session deletes nothing"
save zz
assert_no_file "$old" "pruning: the next save that works does"

# a session that could not be saved keeps its old snapshots, others are pruned
tmuxp new-session -d -s old
save old
last="$TEST_PERSIST_DIR/$(readlink "$TEST_PERSIST_DIR/old_last")"
touch_days_ago 10 "$last"
older="$TEST_PERSIST_DIR/old_20200101T000000.tgz"
: > "$older"
touch_days_ago 30 "$older"
: > "$old"
touch_days_ago 30 "$old"
arm "list-windows -t $(target old) -F window*" "tmux kill-session -t old"
save all
fired "pruning after a dropped save"
assert_file "$last" "pruning: a dropped save keeps the session's old snapshot"
assert_file "$older" "pruning: a dropped save keeps the session's older snapshots too"
assert_file "$TEST_PERSIST_DIR/old_last" "pruning: a dropped save keeps its last pointer"
assert_no_file "$old" "pruning: the other sessions are pruned"

# --- the server is replaced during the save, by one where a session has the same id ---
# Prints the code for an action. The new server has the default retention of 7 days.
replace_server() { # id new-name [state of the new session]
	cat <<-EOF
	tmux kill-server
	for i in {1..100}; do tmux -f /dev/null new-session -d -s other 2>/dev/null && break; /bin/sleep 0.1; done
	for ((i = 1; i < ${1#?}; i++)); do tmux new-session -d -s next; tmux kill-session -t next; done
	tmux new-session -d -s '$2'
	[ -z '$3' ] || tmux set-option -t '$2:' @persist-session '$3'
	tmux list-sessions -F '#{session_id} #{session_name}' > '$BIN_DIR/sessions'
	tmux set -g @persist-dir '$TEST_PERSIST_DIR'
	: > '$BIN_DIR/calls'
	EOF
}
assert_same_id() { # id new-name label
	assert_eq "$(\grep " $2\$" "$BIN_DIR/sessions")" "$1 $2" "$3: the new session has the old one's id"
}
id_of() { tmuxp list-sessions -F '#{session_name} #{session_id}' | sed -n "s/^$1 //p"; }

tmuxp new-session -d -s again
show again: IMPORTANT
save again
tmuxp set -g @persist-delete-backup-after 365
touch_days_ago 30 "$TEST_PERSIST_DIR/$(readlink "$TEST_PERSIST_DIR/zz_last")"
before="$(state)"
next_second
id="$(id_of again)"
arm "list-windows -t $(target again) -F window*" "tmux \"\$@\"; $(replace_server "$id" again); exit"
save_outside quiet again
fired "server is replaced"
assert_same_id "$id" again "server is replaced"
assert_unchanged "$before" "server is replaced: nothing in the persist dir changed"

# The same at other moments. Nobody asked for what has the id now.
#   lookup  right after the name was looked up, before any other call
#   groups  later, but before the save has asked for the session's panes
#   turn    before the turn of a later session of "all"
#   hook    in the user's hook, after everything is staged. The save's own file, with the
#           text of the old server, may stay then, but "last" must not move.
check_replaced() { # label new-name moment save-arguments...
	local label="$1" new_name="$2" moment="$3" id before first now replace
	shift 3
	_kill_test_server_and_wait
	tmuxp -f /dev/null new-session -d -s first
	tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"
	tmuxp set -g @persist-save-command-strategy pgrep
	tmuxp set -g @persist-delete-backup-after 365
	tmuxp new-session -d -s second
	round=$((round + 1))
	show first: "FIRST_$round"
	show second: "SECOND_$round"
	save second
	assert_contains "$(contents second 0.0)" "SECOND_$round" "$label: has a snapshot"
	show second: "MORE_$round"   # or a save would find nothing new to store
	before="$(state | \grep -v '^first_')"
	first="$(state | \grep '^first_')"
	next_second
	id="$(id_of second)"
	replace="$(replace_server "$id" "$new_name")"
	case "$moment" in
		lookup) arm 'list-windows -t * -F #{session_name}' "tmux \"\$@\"; $replace; exit" ;;
		groups) arm 'list-sessions -F #{session_grouped}*' "$replace" ;;
		turn) arm "*-t $(target second)*" "$replace" ;;
		hook)
			tmuxp set -g @persist-hook-post-save-layout "tmux display-message -p in-the-hook; :"
			arm 'display-message -p in-the-hook' "$replace" ;;
	esac
	rm -f "$BIN_DIR/calls"
	save_outside "$@" > /dev/null
	fired "$label"
	assert_same_id "$id" "$new_name" "$label"
	if [ "$moment" = hook ]; then
		assert_eq "$(\grep '@persist-session' "$BIN_DIR/calls" | \grep -vF '#{pid}')" "" "$label: no call reads the state without checking the server"
		assert_eq "$(tmuxp show-options -qv -t "$id:" @persist-session)" "" "$label: the new session's state is not changed"
		now="$(state | \grep -v '^first_')"
		assert_eq "$(\grep -vE '^second_[0-9]+T' <<< "$now")" "$(\grep -vE '^second_[0-9]+T' <<< "$before")" "$label: last does not move, and there are no files of other sessions"
		return
	fi
	if [ "$moment" = turn ]; then
		assert_ne "$(state | \grep '^first_')" "$first" "$label: the session before it is saved"
	else
		assert_eq "$(state | \grep '^first_')" "$first" "$label: the other session is not saved"
	fi
	assert_unchanged "$before" "$label: nothing else in the persist dir changed" first
}
# Other names each time: a session stored before with the same contents is not stored again.
check_replaced "replaced right after the lookup"       second   lookup quiet second
check_replaced "replaced after the lookup, same name"  second   groups quiet second
check_replaced "replaced after the lookup, other name" stranger groups quiet second
check_replaced "replaced before its turn, same name"   second   turn   quiet all
check_replaced "replaced before its turn, other name"  intruder turn   quiet all
check_replaced "replaced in the hook, quiet save"      second   hook   quiet second
check_replaced "replaced in the hook, manual save"     second   hook   second

# The same right before a call that reads or changes the session's state, however many
# calls that takes: a check of the server in an earlier call is too early.
#   read         for the last check, after everything is staged
#   done         after the snapshot is published
#   unfinished   after the message that the restore was interrupted
check_state_replaced() { # label new-name moment state save-arguments...
	local label="$1" new_name="$2" moment="$3" old_state="$4" id before now replace
	shift 4
	_kill_test_server_and_wait
	tmuxp -f /dev/null new-session -d -s first
	tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"
	tmuxp set -g @persist-save-command-strategy pgrep
	tmuxp new-session -d -s second
	round=$((round + 1))
	show second: "SECOND_$round"
	save second
	assert_contains "$(contents second 0.0)" "SECOND_$round" "$label: has a snapshot"
	show second: "MORE_$round"
	before="$(state | \grep -vE '^second_[0-9]+T')"
	next_second
	id="$(id_of second)"
	[ -z "$old_state" ] || tmuxp set-option -t "$id:" @persist-session "$old_state"
	replace="$(replace_server "$id" "$new_name" "$old_state")"
	rm -f "$BIN_DIR/sessions"
	case "$moment" in
		read)   # armed by the hook, because the state is read at the start as well
			arm '*@persist-session*' "$replace"
			mv "$BIN_DIR/armed" "$BIN_DIR/later"
			tmuxp set -g @persist-hook-post-save-layout "/bin/mv '$BIN_DIR/later' '$BIN_DIR/armed'; :" ;;
		done) arm '*set*@persist-session*done*' "$replace" ;;
		unfinished)
			arm '*set*@persist-session*unfinished*' "$replace"
			attach_control_client second ;;
	esac
	save_outside "$@" > /dev/null
	detach_all_control_clients
	fired "$label"
	assert_file "$BIN_DIR/sessions" "$label: the server was replaced"
	assert_same_id "$id" "$new_name" "$label"
	assert_eq "$(tmuxp show-options -qv -t "$id:" @persist-session)" "$old_state" "$label: the new session's state is not changed"
	if [ "$moment" = done ]; then
		assert_contains "$(contents second 0.0)" "MORE_$round" "$label: the snapshot was published before"
	else
		now="$(state | \grep -vE '^second_[0-9]+T')"
		assert_eq "$now" "$before" "$label: the latest snapshot is unchanged"
	fi
}
interrupted="restoring-$(sh -c 'echo $$')-$(date +%s)"   # of a process that has ended
check_state_replaced "replaced before the last look at the state" second read "" second
check_state_replaced "replaced before the state is set to done, same name" second done "" second
check_state_replaced "replaced before the state is set to done, other name" stranger done "" second
check_state_replaced "replaced before the state is set to unfinished, same name" second unfinished "$interrupted" quiet second
check_state_replaced "replaced before the state is set to unfinished, other name" stranger unfinished "$interrupted" quiet second

teardown
assert_no_file "$BIN_DIR/recursion" "the stand-in was never nested"
remove_test_folder "$BIN_DIR"
finish
