#!/usr/bin/env bash
# What a restore reports, what it does with a damaged snapshot, which hooks it runs, and
# that snapshots of every earlier format still come back completely.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- damaged snapshots ---
DAMAGED="cut1 cut2 contents empty nopanes deleted"
# Without "deleted": a link that names nothing may be removed.
links() { ls -l "$DIR" | sed -n 's/.* \([^ ]*_last -> .*\)/\1/p' | grep -v '^deleted'; }
# Each has a text that fills several blocks of the archive, before or after the layout.
damaged_snapshots() {
	local session folder="$WORK/snapshot" first second
	for session in $DAMAGED; do
		[ "$session" = contents ] && FORMAT=separate || FORMAT=together
		begin_snapshot "$session"
		add_window 0 saved 1 '*'
		[ "$session" = nopanes ] || add_pane 0 0 "prog saved_$session" "" 1
		head -c 60000 /dev/urandom > "$folder/pane_contents/pane-$session:0.0"
		end_snapshot
		case "$session" in
			cut1|cut2)
				first=./layout second=./pane_contents
				[ "$session" = cut1 ] || first=./pane_contents second=./layout
				tar czf "$WORK/whole" -C "$folder" "$first" "$second"
				head -c 30000 "$WORK/whole" > "$DIR/$made" ;;
			contents) damage_snapshot "$made" ;;
			empty) : > "$DIR/$made" ;;
			deleted) echo "/bin/rm -f '$DIR/$made'" > "$WORK/delete" ;;
		esac
	done
	FORMAT=together
	si_act all before 'tar x*deleted_*' "$WORK/delete"
	lone_snapshot good
	links_before="$(links)"
}
assert_damaged() { # label
	local session
	for session in $DAMAGED; do
		if [ "$session" = deleted ]; then
			assert_says all deleted "$1: deleted is reported"
		else
			assert_contains "$(run_errors all | grep -i 'older snapshots')" "$session" "$1: $session is reported, and that older ones may exist"
		fi
		assert_started "saved_$session" 0 "$1: $session is not started"
	done
	assert_eq "$(links)" "$links_before" "$1: the links are the same"
	assert_started_once "$1" saved_good
}
damaged() {
	local session label="damaged, not live"
	damaged_snapshots
	restore_run all quiet all
	assert_damaged "$label"
	assert_only_sessions "$label" good
	end_case "$label"

	label="damaged, live"
	new_idle $DAMAGED
	for session in $DAMAGED; do
		tmuxp rename-window -t "$session:0" mine
		note_pane "$session" "$(live_panes "$session")"
	done
	damaged_snapshots
	restore_run all quiet all
	assert_damaged "$label"
	for session in $DAMAGED; do
		assert_survives "$session" "$label: the pane is kept ($session)"
		assert_eq "$(listing "$session")" "0.0 mine 11|" "$label: nothing is created or renamed ($session)"
	done
	assert_young "$label" $DAMAGED
	end_case "$label"
}

# --- a link that names a missing file ---
# The newest by name is damaged, and the file times are the other way round.
missing_latest() {
	local number request label good
	for FORMAT in together separate; do
		for request in fixed all; do
			label="a missing file, $FORMAT, $request"
			for number in 1 2 3; do
				begin_snapshot fixed
				add_window 0 saved 1 '*'
				add_pane 0 0 "prog saved_$number" "OWN_$number" 1
				end_snapshot $((number * 3600)) "2026010${number}T000000"
				[ "$number" != 2 ] || good="$made"
			done
			damage_snapshot "$made"
			age_snapshot "$made" 10800
			point_last fixed "fixed_20260109T000000.${made##*.}"
			restore_run fixed quiet "$request"
			assert_started_once "$label" saved_2
			assert_eq "$(screen "$(live_panes fixed)" | grep -o 'OWN_.')" OWN_2 "$label: its own text"
			assert_eq "$(grep -c . "$WORK/starts")" 1 "$label: no other program"
			assert_eq "$(last_of fixed)" "$good" "$label: the link names the newest complete one"
			end_case "$label"
		done
	done
	FORMAT=together
}

# --- the message ---
REPORTED="tooold broken refusing owned keeping unfinish"
refused_snapshot() {
	begin_snapshot refusing
	add_window 0 first 1 '*'
	add_pane 0 0 "prog bad$(printf '\001')x" "" 1
	end_snapshot
}
# The restore of "owned" is held, and ps knows it.
hold_owner() {
	new_idle owned
	lone_snapshot owned
	si_hold owner owner before 'tmux *split-window*'
	start_restore_run owner quiet owned
	held_at owner || return
	note_pane owned "$(live_panes owned)"
	{ tmuxp list-panes -a -F '#{pane_pid} bash'; echo "$started bash $RESTORE quiet owned"; } > "$WORK/processes"
	si_ps terminal "$WORK/processes"
}
# One session for each result.
every_result() {
	new_idle keeping
	lone_snapshot restored keeping
	lone_snapshot tooold
	age_snapshot "$made" $((30 * 86400))
	lone_snapshot broken
	damage_snapshot "$made"
	refused_snapshot
	begin_snapshot unfinish
	add_window 0 first 1 '*'
	add_pane 0 0 "" "" 1
	add_pane 0 1 ""
	end_snapshot
	si_fail all 'tmux *split-window*' fail
	hold_owner
	appear_aged keeping 60
}
messages_of() { run_messages "$1" | grep -v 'Restoring\.\.\.'; } # run
the_message() {
	local label text session
	new_idle home
	KEPT_SESSION=home
	start_client home
	for label in "a message" "quiet"; do
		every_result
		if [ "$label" = quiet ]; then restore_run all quiet all; else restore_run all all; fi
		assert_eq "$RUN_STATUS" 0 "$label: exit code"
		assert_survives owned "$label: the owned session is unchanged"
		if [ "$label" = quiet ]; then
			assert_eq "$(messages_of all)" "" "$label: no message"
			text="$(run_errors all)"
		else
			assert_eq "$(messages_of all | grep -c .)" 1 "$label: one"
			text="$(messages_of all)"
			for session in $REPORTED; do assert_says all "$session" "$label: $session is on stderr"; done
		fi
		for session in $REPORTED; do assert_contains "$text" "$session" "$label: names $session"; done
		assert_contains "$text" "prog bad" "$label: names the refused command"
		assert_contains "$text" "prog saved_keeping" "$label: names the program of a kept shell"
		assert_not_contains "$text" "'restored'" "$label: does not name a restored session"
		si_go owner
		finish_run owner
		end_case "$label"
	done
	refused_snapshot
	restore_run name refusing
	assert_eq "$RUN_STATUS" 0 "by name: exit code"
	assert_contains "$(messages_of name)" "prog bad" "by name: names the refused command"
	KEPT_SESSION=""
	end_client
	end_case "by name"
}

# --- hooks ---
hooks_ran() { tr '\n' ' ' < "$WORK/order"; }
hooks_in_order() {
	local name label
	for name in pre-restore-all pre-restore-pane-processes post-restore-all; do
		tmuxp set -g "@persist-hook-$name" "echo $name >> '$WORK/order'"
	done
	lone_snapshot missing
	restore_run missing quiet all
	assert_eq "$(hooks_ran)" "pre-restore-all pre-restore-pane-processes post-restore-all " "hooks, a missing session"
	wait_started saved_missing
	: > "$WORK/order"
	restore_run complete quiet all
	assert_eq "$(hooks_ran | sed 's/pre-restore-pane-processes //')" "pre-restore-all post-restore-all " "hooks, a complete session"
	end_case "hooks"

	label="hooks, a damaged and an old session"
	: > "$WORK/order"
	lone_snapshot damaged
	damage_snapshot "$made"
	lone_snapshot tooold
	age_snapshot "$made" $((30 * 86400))
	restore_run skipped quiet all
	assert_eq "$(hooks_ran)" "" "$label"
	end_case "$label"

	label="hooks, a session that is being restored"
	if hold_owner; then
		: > "$WORK/order"
		restore_run skipped quiet all
		assert_eq "$(hooks_ran)" "" "$label"
		si_go owner
	fi
	finish_run owner
	end_case "$label"
	for name in pre-restore-all pre-restore-pane-processes post-restore-all; do tmuxp set -g "@persist-hook-$name" ""; done
}

# --- older snapshots ---
old_layout() { # session
	printf 'pane\t%s\t0\t1\t:*Z\t0\ttitle0\t:/tmp\t0\tbash\t:prog %s_0_0\n' "$1" "$1"
	printf 'pane\t%s\t0\t1\t:*Z\t1\ttitle1\t:/\t1\tbash\t:\n' "$1"
	printf 'pane\t%s\t2\t0\t:-\t0\ttitle2\t:/\t1\tbash\t:prog %s_2_0\n' "$1" "$1"
	printf 'window\t%s\t0\t:first\t1\t:*Z\t%s\t:\n' "$1" "$(layout_text '80x24,0,0[80x6,0,0,1,80x17,0,7,2]')"
	printf 'window\t%s\t2\t:second\t0\t:-\t%s\toff\n' "$1" "$(layout_text '80x24,0,0,3')"
}
assert_old() { # label
	local place
	assert_eq "$(tmuxp list-panes -s -t old: -F '#{window_index}.#{pane_index} #{window_name} #{window_active}#{pane_active}#{window_zoomed_flag} #{pane_title}' | tr '\n' '|')" \
		"0.0 first 101 title0|0.1 first 111 title1|2.0 second 010 title2|" "$1: windows, panes, titles, focus and zoom"
	assert_eq "$(tmuxp list-panes -t old:0 -F '#{pane_current_path}' | head -1)" "$(cd /tmp && pwd -P)" "$1: the folder"
	tmuxp resize-pane -Z -t old:0
	assert_eq "$(tmuxp list-panes -t old:0 -F '#{pane_width}x#{pane_height}' | tr '\n' ' ')" "80x6 80x17 " "$1: the layout"
	for place in 0.0 0.1 2.0; do assert_contains "$(screen "old:$place")" "OWN_$place" "$1: text of $place"; done
}
old_formats() {
	local folder="$WORK/old" format place label
	mkdir -p "$folder/pane_contents"
	for place in 0.0 0.1 2.0; do echo "OWN_$place" > "$folder/pane_contents/pane-old:$place"; done
	old_layout old > "$folder/layout"
	for format in together separate "10 fields"; do
		label="an older snapshot, $format"
		if [ "$format" = together ]; then
			tar czf "$DIR/old_20250101T000000.tgz" -C "$folder" ./layout ./pane_contents
			ln -s old_20250101T000000.tgz "$DIR/old_last"
		else
			if [ "$format" = separate ]; then cat "$folder/layout"; else cut -f 1-10 "$folder/layout"; fi > "$DIR/old_20250101T000000.txt"
			tar czf "$DIR/old_20250101T000000_pane_contents.tgz" -C "$folder" ./pane_contents
			ln -s old_20250101T000000.txt "$DIR/old_last"
		fi
		restore_run old quiet old
		if [ "$format" = "10 fields" ]; then
			assert_eq "$(cat "$WORK/starts")" "" "$label: no program"
		else
			assert_started_once "$label" old_0_0 old_2_0
		fi
		assert_old "$label"
		end_case "$label"
	done

	label="a snapshot of tmux-resurrect"
	{ old_layout old; old_layout other; } > "$DIR/tmux_resurrect_20250101T000000.txt"
	ln -s tmux_resurrect_20250101T000000.txt "$DIR/last"
	tar czf "$DIR/pane_contents.tar.gz" -C "$folder" ./pane_contents
	run load "$PLUGIN_DIR/persist.tmux"
	restore_run old quiet all
	assert_started_once "$label" old_0_0 old_2_0 other_0_0 other_2_0
	assert_old "$label"
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases damaged missing_latest the_message hooks_in_order old_formats
restore_teardown
finish
