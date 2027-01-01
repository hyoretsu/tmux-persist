#!/usr/bin/env bash
# A save that is paused for long, or overtaken again and again: the old snapshot that a
# restore reads stays, and the latest snapshot is complete at every moment.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
assert_fixture_is_saved alpha
tmuxp set -g @persist-max-snapshots 1

# --- a restore reads the old snapshot right before the link moves on ---
for format in together separate; do
	use_format "$format"
	label="restore right before the switch ($format)"
	old_snapshot_case
	before="$(snapshot_checksums "$old")"
	if hold_save switch; then
		start_restore alpha
		release_save
		run_prune P
		kill_restore
		assert_eq "$(restore_read)" "$old" "$label: it reads the old snapshot"
		assert_eq "$(snapshot_checksums "$old")" "$before" "$label: the old snapshot is there, unchanged"
		IFS=$'\n' eval 'assert_recent "$label: its time is refreshed" $(files_of "$old")'
	else
		finish_run A
	fi
	si_check "$label"
done

# --- the held save's own file is pruned by another save ---
for format in together separate; do
	use_format "$format"
	for killed in false true; do
		label="own file pruned while held ($format)"
		$killed && label="own file pruned, then the save is killed ($format)"
		old_snapshot_case
		si_audit "$DIR"
		if hold_save refresh; then
			own="$(own_snapshot)"
			age_snapshot "$own" 7200
			say_second
			run B "$SAVE" quiet alpha
			assert_eq "$(checksums "$DIR/$own")" "$own " "$label: the other save deletes it"
			$killed && kill_run A
			si_go "$held_place"
			$killed || finish_run A
			finish_children A
			assert_last_complete alpha "$label: the latest snapshot is complete"
			assert_contains "$(last_text alpha)" "$second" "$label: and has the newest text"
		else
			finish_run A
		fi
		si_check "$label"
	done
done

# --- its own file is too old to be trusted ---
use_format together
own_file_age() { # seconds label expected
	label="own file $2 old"
	old_snapshot_case
	if hold_save refresh; then
		age_snapshot "$(own_snapshot)" "$1"
		say_second
		release_save
		if [ "$3" = again ]; then
			assert_contains "$(last_text alpha)" "$second" "$label: captured again"
		else
			assert_contains "$(last_text alpha)" "$first" "$label: kept"
			assert_not_contains "$(last_text alpha)" "$second" "$label: not captured again"
		fi
	else
		finish_run A
	fi
	si_check "$label"
}
own_file_age 660 "11 minutes" again
own_file_age 540 "9 minutes" kept

# --- overtaken every time ---
# Moves the link whenever the save refreshes the file that it names.
for mode in quiet manual; do
	if [ "$mode" = quiet ]; then use_format together; else use_format separate; fi
	label="overtaken every time, $mode"
	old_snapshot_case
	make_snapshot alpha 20200102T000000 moved; moved="$made"
	[ "$mode" = quiet ] || set_state alpha unfinished
	cat > "$WORK/flip" <<EOF
now="\$("\$SI_REAL_readlink" "$DIR/alpha_last")"
case " \$* " in *"/\$now "*) ;; *) exit 0 ;; esac
next="$moved"
[ "\$now" = "$old" ] || next="$old"
"\$SI_REAL_ln" -s "\$next" "$WORK/flipped"
"\$SI_REAL_mv" -f "$WORK/flipped" "$DIR/alpha_last"
echo "\$next" >> "$WORK/flips"
EOF
	rm -f "$WORK/flips" "$WORK/hooks"
	si_act A after 'touch -c*' "$WORK/flip"
	tmuxp set -g @persist-hook-post-save-layout "echo >> '$WORK/hooks' #"
	if [ "$mode" = quiet ]; then run A "$SAVE" quiet alpha; else run A "$SAVE" alpha; fi
	tmuxp set -g @persist-hook-post-save-layout ""
	assert_file "$WORK/flips" "$label: the link was moved"
	assert_eq "$(si_log A | grep -c '^tar c')" "3" "$label: three attempts"
	assert_eq "$(wc -l < "$WORK/hooks" | tr -d ' ')" "3" "$label: the layout hook runs in each"
	case "$(last_of alpha)" in
		"$old"|"$moved") _ok "$label: the link is as the other one left it" ;;
		*) _ko "$label: the link is as the other one left it ($(last_of alpha))" ;;
	esac
	if [ "$mode" = quiet ]; then
		assert_contains "$(run_errors A)" "alpha" "$label: stderr names the session"
	else
		assert_contains "$(run_messages A | grep 'not saved')" "alpha" "$label: the message names the session"
		assert_eq "$(state_of alpha)" "unfinished" "$label: the state stays"
	fi
	si_check "$label"
done

fixture_teardown
finish
