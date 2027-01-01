#!/usr/bin/env bash
# Two "save all" that overlap: every snapshot holds the panes, windows, commands and
# text of its own session and of no other. ROUNDS sets the number of forced overlaps.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
fixture_pane alpha 0 1
fixture_window alpha 1
fixture_session beta
assert_fixture_is_saved alpha
ROUNDS="${ROUNDS:-20}"

next_texts() {
	new_word text
	say alpha:0.0 "$word"
	say beta:0.0 "$word"
}
# Checks the files that are new since the last call, and that no older one has changed.
: > "$WORK/known"
check_files() { # label
	local session name fault
	checksums "$DIR"/alpha_2* "$DIR"/beta_2* | sort > "$WORK/now"
	[ -z "$(comm -23 "$WORK/known" "$WORK/now")" ] || faults="$faults; $1: changed: $(comm -23 "$WORK/known" "$WORK/now" | head -1)"
	for session in alpha beta; do
		for name in $(session_snapshots "$session"); do
			grep -qF "$name " "$WORK/known" && continue
			fault="$(snapshot_fault "$DIR/$name" "$session")"
			[ -z "$fault" ] || faults="$faults; $1: $name: $fault"
		done
		[ -e "$DIR/${session}_last" ] || faults="$faults; $1: $session has no latest snapshot"
	done
	mv "$WORK/now" "$WORK/known"
}
assert_final_text() { # label
	plain_run B "$SAVE" quiet all
	check_files "last save"
	assert_eq "${faults#; }" "" "$1: every snapshot is right, and none changes"
	assert_last_complete alpha "$1: the latest of the first session"
	assert_last_complete beta "$1: the latest of the second session"
	assert_contains "$(last_text alpha)" "$word" "$1: it has the last text"
	assert_contains "$(last_text beta)" "$word" "$1: the other one too"
}

# --- forced overlaps: the first save is held, the second runs in full ---
# Held before its archive, the first one goes on while the second has the other session
# in its work folder. Otherwise the second ends first.
overlapping_save() {
	if [ "$place" != archive ]; then
		plain_run B "$SAVE" quiet all
		release_save
		return
	fi
	si_hold first-archive B before 'tar c*'
	start_run B "$SAVE" quiet all
	held_at first-archive && next_gate first-archive other-archive B before 'tar c*'
	release_save
	si_go other-archive
	finish_run B
}
new_case alpha beta
make_snapshot alpha 20200101T000000 old; old="$made"; point_last alpha "$old"
make_snapshot beta 20200101T000000 old; point_last beta "$made"
faults=""
overlaps=0
round=0
while [ "$round" -lt "$ROUNDS" ]; do
	[ $((round / 5 % 2)) = 0 ] && use_format together || use_format separate
	case $((round % 5)) in 0) place=archive ;; 1) place=linked ;; 2) place=refresh ;; 3) place=state ;; 4) place=switch ;; esac
	round=$((round + 1))
	si_reset
	next_texts
	old="$(last_of alpha)"
	if hold_save "$place" quiet all; then
		overlaps=$((overlaps + 1))
		overlapping_save
	else
		finish_run A
	fi
	check_files "round $round, held at $place"
	si_check "round $round" | grep -v -e '  ok ' -e 'not reached' > "$WORK/problems"
	[ ! -s "$WORK/problems" ] || faults="$faults; $(head -1 "$WORK/problems")"
	# Without the gates every further round would show the same.
	[ "$overlaps" -eq "$round" ] || [ "$round" -lt 5 ] || break
done
assert_eq "$overlaps" "$ROUNDS" "forced overlaps: in every round"
assert_final_text "forced overlaps"

# --- the same without gates, next to a process that prunes without pause ---
new_case alpha beta
: > "$WORK/known"
faults=""
: > "$WORK/pruning"
( while [ -e "$WORK/pruning" ] && kill -0 $$ 2>/dev/null; do TMUX="$PLUGIN_TMUX" "$WORK/call" prune; done ) >/dev/null 2>&1 &
pruning=$!
for round in 1 2 3 4 5 6 7 8 9 10; do
	[ $((round % 2)) = 0 ] && use_format together || use_format separate
	next_texts
	PLAIN=yes
	start_run A "$SAVE" quiet all
	start_run B "$SAVE" quiet all
	PLAIN=""
	finish_run A
	finish_run B
	check_files "free round $round"
done
rm "$WORK/pruning"
finish_process "$pruning" "the pruning loop"
assert_final_text "free overlaps"

fixture_teardown
finish
