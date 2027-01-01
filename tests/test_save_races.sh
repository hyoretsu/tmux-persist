#!/usr/bin/env bash
# Manual saves during a restore, private work folders and their clean-up, killed saves
# whose children go on, and two migrations at once.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
fixture_session beta
assert_fixture_is_saved alpha
tmuxp set -g @persist-max-snapshots 1

# --- a restore starts and ends while a manual save is held ---
restore_during_manual_save() { # place command...
	label="a whole restore during a manual save, held at: $1"
	old_snapshot_case
	if hold_save "$1" alpha; then
		start_restore alpha
		"${@:2}"
		end_restore
		set_state alpha "done-$(date +%s)"
		release_save
		assert_last_complete alpha "$label: the restored pane and program are saved"
		assert_eq "$(state_of alpha)" "done" "$label: the state is done"
	else
		finish_run A
	fi
	si_check "$label"
}
restore_during_manual_save captured replace_pane alpha 0 0
restore_during_manual_save refresh fixture_pane alpha 0 1

# --- a restore starts while a manual save is held, and goes on ---
label="a restore starts during a manual save"
old_snapshot_case
if hold_save refresh alpha; then
	start_restore alpha
	claimed="$(state_of alpha)"
	release_save
	assert_eq "$(last_of alpha) $(state_of alpha)" "$old $claimed" "$label: link and state stay"
	assert_contains "$(run_messages A | grep alpha)" "restor" "$label: the message says why"
	assert_not_contains "$(run_messages A)" "saved!" "$label: does not say saved"
	kill_restore
else
	finish_run A
fi
si_check "$label"

label="a restore starts right after the switch"
old_snapshot_case
if hold_save switched alpha; then
	start_restore alpha
	claimed="$(state_of alpha)"
	release_save
	assert_eq "$(state_of alpha)" "$claimed" "$label: the state is still the restore's"
	kill_restore
else
	finish_run A
fi
si_check "$label"

# --- work folders left by killed processes ---
new_case alpha
for name in .save.old .restore.old .save.young .restore.young save; do
	mkdir -p "$DIR/$name/pane_contents"
	printf 'pane\tbeta\t0\t1\t:*\t7\ttitle\t:/tmp\t1\tsh\t:left over\n' > "$DIR/$name/layout"
	echo OWN_beta_0_7 > "$DIR/$name/pane_contents/pane-beta:0.7"
done
for name in panes windows; do sed 's/alpha/.save.y/' "$WORK/expected/alpha.$name" > "$WORK/expected/.save.y.$name"; done
make_snapshot .save.y 20200101T000000 text 7200
point_last .save.y "$made"
hidden="$(all_files | grep '^\.save\.y')"
touch_seconds_ago 7200 "$DIR/.save.old" "$DIR/.restore.old" "$DIR/.save.y_last.hash"
touch_seconds_ago 3480 "$DIR/.save.young" "$DIR/.restore.young"
plain_run A "$SAVE" quiet alpha
assert_no_file "$DIR/.save.old" "left work folders: an old one of a save is removed"
assert_no_file "$DIR/.restore.old" "left work folders: an old one of a restore is removed"
assert_file "$DIR/.save.young/pane_contents/pane-beta:0.7" "left work folders: a young one of a save stays"
assert_file "$DIR/.restore.young/pane_contents/pane-beta:0.7" "left work folders: a young one of a restore stays"
assert_last_complete alpha "left work folders: nothing of them is saved"
assert_eq "$(all_files | grep '^\.save\.y')" "$hidden" "left work folders: a session called .save.y keeps its files"

# --- the work folder of a held save is removed ---
for format in together separate; do
	use_format "$format"
	label="work folder removed while held ($format)"
	old_snapshot_case
	if hold_save archive; then
		folder="$(find "$DIR" -maxdepth 1 -type d -name '.save.*')"
		if [ -n "$folder" ]; then
			_ok "$label: there is a private work folder"
			touch_seconds_ago 7200 "$folder"
			say_second
			plain_run B "$SAVE" quiet alpha
			assert_no_file "$folder" "$label: another save removes it"
		else
			_ko "$label: there is a private work folder"
			next_second
			plain_run B "$SAVE" quiet alpha
		fi
		release_save
		assert_all_complete "$label: every snapshot is complete" alpha
		[ -n "$(run_errors A | grep alpha)" ] || [ "$(si_log A | grep -c '^tar c')" -gt 1 ] &&
			_ok "$label: the held save starts over or reports it" || _ko "$label: the held save starts over or reports it"
	else
		finish_run A
	fi
	si_check "$label"
done

# --- save.sh is killed, and its children go on ---
tmuxp set -g @persist-max-snapshots 0
killed_save() { # place format
	label="killed, held at: $1 ($2)"
	use_format "$2"
	old_snapshot_case
	make_snapshot beta 20200101T000000 old; point_last beta "$made"
	set_state beta ""
	say beta:0.0 "$first"
	if hold_save "$1" quiet all; then
		kill_run A
		plain_run B "$SAVE" quiet all
		assert_all_complete "$label: every snapshot is complete at once" alpha beta
		si_go "$1"
		finish_children A
		assert_all_complete "$label: every snapshot is complete after the last child" alpha beta
		assert_contains "$(last_text alpha)" "$first" "$label: the latest snapshot has the text"
		assert_contains "$(last_text beta)" "$first" "$label: that of the other session too"
	else
		finish_run A
	fi
	si_check "$label"
}
killed_save archive together

label="killed, its child goes on while another session is saved"
old_snapshot_case
say beta:0.0 "$first"
if hold_save archive; then
	kill_run A
	si_hold other B before 'tar c*'
	start_run B "$SAVE" quiet beta
	held_at other
	si_go archive
	finish_children A
	si_go other
	finish_run B
	assert_all_complete "$label: every snapshot is complete" alpha beta
else
	finish_run A
fi
si_check "$label"

killed_save archive separate
killed_save contents separate
killed_save refresh together
killed_save switch together

# --- two migrations of tmux-resurrect data at once ---
use_format together
legacy_data() {
	local folder="$WORK/legacy" session
	new_case
	rm -r "$folder" 2>/dev/null
	mkdir -p "$folder/pane_contents"
	for session in alpha beta; do
		make_snapshot "$session" 20200101T000000 old
		cat "$WORK/made/layout" >> "$folder/layout"
		cp "$WORK/made/pane_contents/"* "$folder/pane_contents/"
	done
	empty_persist_dir
	cp "$folder/layout" "$DIR/tmux_resurrect_20200101T000000.txt"
	ln -s tmux_resurrect_20200101T000000.txt "$DIR/last"
	tar czf "$DIR/pane_contents.tar.gz" -C "$folder" ./pane_contents
}
assert_migrated() { # label
	assert_all_complete "$1: every snapshot is complete" alpha beta
	assert_file "$DIR/.migrated_from_resurrect" "$1: marked as done"
	assert_eq "$(find "$DIR" -mindepth 1 -maxdepth 1 -type d)" "" "$1: no work folder is left"
	si_check "$1"
}
legacy_data
si_hold first M before 'tar c*'
start_run M "$WORK/call" migrate_legacy_snapshots
if held_at first; then
	run N "$WORK/call" migrate_legacy_snapshots
	si_go first
fi
finish_run M
assert_migrated "two migrations, the first held before its archive"

legacy_data
si_hold first M after 'tar x*'
si_hold second N before 'tar x*'
start_run M "$WORK/call" migrate_legacy_snapshots
if held_at first; then
	start_run N "$WORK/call" migrate_legacy_snapshots
	held_at second
	si_go first
	finish_run M
	si_go second
	finish_run N
fi
finish_run M
assert_migrated "two migrations, both held at the old contents"

fixture_teardown
finish
