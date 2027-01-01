#!/usr/bin/env bash
# Reading snapshots: unpacking either format, finding the latest one, and repairing a
# "last" link that names a missing file. Also what scripts of users rely on.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
assert_fixture_is_saved alpha
for name in panes windows; do sed 's/alpha/alpha_b/' "$WORK/expected/alpha.$name" > "$WORK/expected/alpha_b.$name"; done

# Runs a function of helpers.sh and prints "<output>|<exit code>", without the folder.
helper() { run call "$WORK/call" "$@"; echo "$(run_output call | sed "s,^$DIR/,,")|$RUN_STATUS"; }
link_and_hash() { [ -L "$DIR/$1_last" ] && printf 'link '; [ -e "$DIR/$1_last.hash" ] && printf 'hash'; }
everything() { ( cd "$DIR" && for f in $(ls -A); do echo "$f $(readlink "$f") $([ -f "$f" ] && cksum < "$f")"; done ); }

unpacks() { # snapshot-name exit-code label
	remove_own "$WORK/target"
	mkdir "$WORK/target"
	assert_eq "$(helper snapshot_unpack "$DIR/$1" "$WORK/target")" "|$2" "unpack ($FORMAT): $3"
}

for format in together separate; do
	use_format "$format"

	# --- unpacking ---
	new_case
	make_snapshot alpha 20200101T000000 text
	unpacks "$made" 0 "a complete snapshot"
	assert_eq "$(diff -r "$WORK/made" "$WORK/target" 2>&1)" "" "unpack ($FORMAT): the same bytes"
	good="$made"
	damage_snapshot "$good"
	unpacks "$good" 1 "a truncated archive"
	make_snapshot alpha 20200101T000000 text
	: > "$DIR/$good"
	unpacks "$good" 1 "0 bytes"
	head -c 3000 /dev/urandom > "$DIR/$good"
	unpacks "$good" 1 "random bytes"
	unpacks "${good/2020/2019}" 1 "a missing file"
	with_layout() { # text
		printf '%b' "$1" > "$WORK/made/layout"
		if [ "$FORMAT" = separate ]; then
			cp "$WORK/made/layout" "$DIR/$good"
		else
			tar czf "$DIR/$good" -C "$WORK/made" ./layout ./pane_contents
		fi
	}
	with_layout 'grouped_session\talpha\tother\t:\t:0\n'
	unpacks "$good" 0 "only a group line"
	with_layout 'window\talpha\t0\t:win0\t1\t:*\tlayout\toff\n'
	unpacks "$good" 1 "only window lines"
	if [ "$format" = separate ]; then
		make_snapshot alpha 20200101T000000 text
		rm "$DIR/$(contents_file "$made")"
		unpacks "$made" 0 "no contents file"
		assert_eq "$(cat "$WORK/target/layout" 2>/dev/null)" "$(cat "$WORK/made/layout")" "unpack ($FORMAT): no contents file, the layout is there"
		assert_eq "$(ls "$WORK/target/pane_contents" 2>/dev/null)" "" "unpack ($FORMAT): no contents file, no contents"
	fi

	# --- the latest snapshot ---
	new_case
	make_snapshot alpha 20200102T000000 text; second="$made"
	make_snapshot alpha 20200101T000000 text; first="$made"
	point_last alpha "$first"
	before="$(everything)"
	assert_eq "$(helper snapshot_last alpha)" "$first|0" "latest ($FORMAT): the file the link names, not the newest"
	assert_eq "$(everything)" "$before" "latest ($FORMAT): nothing changes"
	new_case
	assert_eq "$(helper snapshot_last alpha)" "|1" "latest ($FORMAT): no snapshot"
	make_snapshot alpha 20200101T000000 text; first="$made"
	make_snapshot alpha 20200102T000000 text; second="$made"
	before="$(everything)"
	assert_eq "$(helper snapshot_last alpha)" "|1" "latest ($FORMAT): files, but no link"
	assert_eq "$(everything)" "$before" "latest ($FORMAT): files, but no link: nothing changes"
	make_snapshot alpha 20200103T000000 text; third="$made"
	damage_snapshot "$third"
	point_last alpha "${third/0103/0104}"
	assert_eq "$(helper snapshot_last alpha)" "$second|0" "repair ($FORMAT): the newest complete snapshot"
	assert_eq "$(last_of alpha)" "$second" "repair ($FORMAT): the link names it, without a folder"
	new_case
	make_snapshot alpha 20200103T000000 text; damage_snapshot "$made"
	make_snapshot alpha_b 20200101T000000 text; other="$made"
	point_last alpha "${made/0101/0105}"
	point_last alpha_b "$other"
	assert_eq "$(helper snapshot_last alpha)" "|1" "repair ($FORMAT): no complete snapshot of this session"
	assert_eq "$(link_and_hash alpha)" "" "repair ($FORMAT): no complete snapshot, link and hash are removed"
	assert_eq "$(last_of alpha_b)|$(link_and_hash alpha_b)" "$other|link hash" "repair ($FORMAT): a session with a longer name is untouched"
	si_check "latest ($FORMAT)"

	# --- repair chooses by the time in the name ---
	for caller in "snapshot_last alpha" prune; do
		new_case
		make_snapshot alpha 20200102T000000 text 172800; second="$made"
		make_snapshot alpha 20200101T000000 text 0; first="$made"
		point_last alpha "${second/0102/0103}"
		helper $caller >/dev/null
		assert_eq "$(last_of alpha)" "$second" "repair by ${caller% *} ($FORMAT): newest by name, not by file time"
		assert_eq "$(session_snapshots alpha | wc -l | tr -d ' ')" "2" "repair by ${caller% *} ($FORMAT): nothing is deleted"
	done

	# --- pruning repairs, and deletes nothing in the same run ---
	new_case
	tmuxp set -g @persist-max-snapshots 1
	make_snapshot alpha 20200102T000000 text 2592000; second="$made"
	make_snapshot alpha 20200101T000000 text 2588400; first="$made"
	point_last alpha "${second/0102/0103}"
	run_prune P
	assert_eq "$(last_of alpha)" "$second" "prune with a broken link ($FORMAT): repaired"
	assert_eq "$(session_snapshots alpha | tr '\n' ' ')" "$first $second " "prune with a broken link ($FORMAT): nothing is deleted"
	run_prune P
	assert_eq "$(session_snapshots alpha)" "$second" "the prune after it ($FORMAT): only the other one is deleted"
	assert_last_complete alpha "the prune after it ($FORMAT): the latest is complete"
	tmuxp set -g @persist-max-snapshots 0
	si_check "prune with a broken link ($FORMAT)"

	# --- a repair without space to unpack a snapshot, which can still be read ---
	for caller in "snapshot_last alpha" prune; do
		label="no space, repair by ${caller% *} ($FORMAT)"
		new_case
		make_snapshot alpha 20200101T000000 text 172800; good="$made"
		make_snapshot alpha 20200102T000000 text 172800; damage_snapshot "$made"
		age_snapshot "$made" 172800
		point_last alpha "${made/0102/0103}"
		before="$(everything)"
		si_fail R 'tar x* -C *' fail
		run R "$WORK/call" $caller
		assert_contains "$(si_log R)" " -C " "$label: it tried to unpack"
		[ "$caller" = prune ] || assert_eq "$(run_output R)|$((RUN_STATUS != 0))" "|1" "$label: fails"
		assert_eq "$(everything)" "$before" "$label: link, hash and snapshots stay"
		helper $caller >/dev/null
		assert_eq "$(last_of alpha)" "$good" "$label: finds the snapshot when there is space again"
		new_case
		make_snapshot alpha 20200102T000000 text 172800; damage_snapshot "$made"
		point_last alpha "${made/0102/0103}"
		si_fail R 'tar x* -C *' fail
		run R "$WORK/call" $caller
		assert_eq "$(link_and_hash alpha)" "" "$label: link and hash go if every snapshot is damaged"
		si_check "$label"
	done

	# --- the newest one is cut off after its layout ---
	label="newest cut off after its layout ($FORMAT)"
	new_case
	make_snapshot alpha 20200101T000000 text; good="$made"
	make_snapshot alpha 20200102T000000 text
	head -c 200000 /dev/urandom > "$WORK/made/pane_contents/pane-alpha:0.0"
	if [ "$FORMAT" = separate ]; then
		archive="$(contents_file "$made")"
		tar czf "$WORK/whole" -C "$WORK/made" ./pane_contents
		cut_layout="$(cat "$DIR/$made")"
	else
		archive="$made"
		tar czf "$WORK/whole" -C "$WORK/made" ./layout ./pane_contents
	fi
	head -c 100000 "$WORK/whole" > "$DIR/$archive"
	[ "$FORMAT" = separate ] || cut_layout="$(tar xzOf "$DIR/$archive" ./layout 2>/dev/null)"
	assert_contains "$cut_layout" "pane	alpha" "$label: its layout can still be read"
	point_last alpha "${made/0102/0103}"
	assert_eq "$(helper snapshot_last alpha)|$(last_of alpha)" "$good|0|$good" "$label: a repair takes the older one"

	# --- no space for the newest one, but for an older one ---
	label="no space for the newest ($FORMAT)"
	new_case
	make_snapshot alpha 20200101T000000 text
	make_snapshot alpha 20200102T000000 text; newest="$made"
	point_last alpha "${made/0102/0103}"
	before="$(everything)"
	si_fail R 'tar x*20200102T000000* -C *' fail
	run R "$WORK/call" snapshot_last alpha
	assert_contains "$(si_log R)" " -C " "$label: it tried to unpack"
	assert_eq "$(run_output R)|$((RUN_STATUS != 0))" "|1" "$label: a repair fails"
	assert_eq "$(everything)" "$before" "$label: and does not take the older one"
	assert_eq "$(helper snapshot_last alpha)" "$newest|0" "$label: with space it takes the newest"
	si_check "$label"

	# --- an automatic save repairs, even while it may not save ---
	new_case alpha
	make_snapshot alpha 20200101T000000 text; first="$made"
	make_snapshot alpha 20200102T000000 text; second="$made"
	point_last alpha "${second/0102/0103}"
	set_state alpha unfinished
	new_word new
	say alpha:0.0 "$word"
	run A "$SAVE" quiet alpha
	assert_eq "$(last_of alpha) $(state_of alpha)" "$second unfinished" "automatic save that may not save ($FORMAT): repairs the link, the state stays"
	si_check "automatic save that may not save ($FORMAT)"
	set_state alpha ""

	# --- repair next to sessions whose files look like snapshots of alpha ---
	for other in $CONFUSING_NAMES; do
		label="repair next to $other ($FORMAT)"
		borrow_panes alpha "$other"
		for own in none older; do
			new_case
			make_snapshot "$other" 20200103T000000 text; theirs="$made"
			point_last "$other" "$theirs"
			result="|1"
			if [ "$own" = older ]; then make_snapshot alpha 20200101T000000 text; result="$made|0"; fi
			before="$(everything)"
			point_last alpha "alpha_20200105T000000.${theirs##*.}"
			assert_eq "$(helper snapshot_last alpha)" "$result" "$label: finds only alpha's own ($own)"
			assert_eq "$(last_of alpha)" "${result%|*}" "$label: the link never names another session's ($own)"
			assert_eq "$(everything | grep -v '^alpha_last')" "$before" "$label: nothing else changes ($own)"
		done
		new_case
		make_snapshot alpha 20200109T000000 text
		make_snapshot "$other" 20200101T000000 text
		make_snapshot "$other" 20200102T000000 text; theirs="$made"
		point_last "$other" "${theirs/0102T/0103T}"
		assert_eq "$(helper snapshot_last "$other")" "$theirs|0" "$label: its own repair finds its newest"
		assert_eq "$(last_of "$other")" "$theirs" "$label: its link names it"
		si_check "$label"
	done

	# --- a repair overtaken by someone who sets the link ---
	tmuxp set -g @persist-max-snapshots 1
	for moment in 'after:tar *20200102T000000*' 'after:touch -c*20200102T000000*'; do
		label="overtaken repair, held at ${moment#*:} ($FORMAT)"
		new_case
		make_snapshot alpha 20200101T000000 old 7200; old="$made"
		make_snapshot alpha 20200102T000000 new 7200; new="$made"
		point_last alpha "${new/0102/0103}"
		before="$(snapshot_checksums "$old")"
		si_hold chosen R "${moment%%:*}" "${moment#*:}"
		start_run R "$WORK/call" snapshot_last alpha
		if held_at chosen; then
			point_last alpha "$old"
			start_restore alpha
			si_go chosen
			finish_run R
			run_prune P
			assert_eq "$(restore_read)" "$old" "$label: a restore reads the old snapshot"
			assert_eq "$(run_output R)" "$DIR/$old" "$label: the repair prints the file the link names now"
			assert_eq "$(last_of alpha)" "$old" "$label: the link stays"
			assert_eq "$(snapshot_checksums "$old")" "$before" "$label: the old snapshot is there, unchanged"
			kill_restore
		fi
		finish_run R
		si_check "$label"
	done
	tmuxp set -g @persist-max-snapshots 0

	# --- the chosen snapshot disappears ---
	new_case
	make_snapshot alpha 20200101T000000 old; old="$made"
	make_snapshot alpha 20200102T000000 new; new="$made"
	point_last alpha "${new/0102/0103}"
	si_hold chosen R after 'tar *20200102T000000*'
	start_run R "$WORK/call" snapshot_last alpha
	if held_at chosen; then
		delete_snapshot "$new"
		si_go chosen
		finish_run R
		assert_ne "$(last_of alpha)" "$new" "chosen snapshot deleted ($FORMAT): the link does not name it"
		assert_eq "$(helper snapshot_last alpha)" "$old|0" "chosen snapshot deleted ($FORMAT): then the next one"
	fi
	finish_run R
	si_check "chosen snapshot deleted ($FORMAT)"

	# --- a save publishes while a repair finds nothing ---
	new_case alpha
	make_snapshot alpha 20200101T000000 old; damage_snapshot "$made"
	point_last alpha "${made/0101/0103}"
	si_hold failed R after 'tar *20200101T000000*'
	start_run R "$WORK/call" snapshot_last alpha
	if held_at failed; then
		new_word new
		say alpha:0.0 "$word"
		run A "$SAVE" quiet alpha
		saved="$(last_of alpha) $(cat "$DIR/alpha_last.hash")"
		assert_contains "$(last_text alpha)" "$word" "save during a repair without result ($FORMAT): saved"
		si_go failed
		finish_run R
		assert_eq "$(last_of alpha) $(cat "$DIR/alpha_last.hash" 2>/dev/null)" "$saved" "save during a repair without result ($FORMAT): link and hash stay"
		assert_last_complete alpha "save during a repair without result ($FORMAT): complete"
	fi
	finish_run R
	si_check "save during a repair without result ($FORMAT)"

	# --- a user's own script ---
	new_case alpha
	new_word first
	say alpha:0.0 "$word"
	run A "$SAVE" quiet alpha
	assert_eq "$RUN_STATUS" "0" "user script ($FORMAT): a save exits with 0"
	assert_eq "$(last_of alpha | grep -c /)|$([ -f "$DIR/$(last_of alpha)" ] && echo file)" "0|file" "user script ($FORMAT): the link is relative, to a file in the same folder"
	assert_eq "$(wc -l < "$DIR/alpha_last.hash" | tr -d ' ')" "1" "user script ($FORMAT): one line in the hash file"
	if [ "$format" = together ]; then
		assert_contains "$(tar xzOf "$DIR/alpha_last" ./layout)" "pane	alpha	" "user script ($FORMAT): the layout is ./layout in the archive"
	fi
	make_snapshot alpha 20200101T000000 old; old="$made"
	point_last alpha "$old"
	before="$(checksums "$DIR"/alpha_2*)"
	new_word second
	say alpha:0.0 "$word"
	next_second
	run A "$SAVE" quiet alpha
	assert_contains "$(last_text alpha)" "$word" "user script ($FORMAT): saving goes on after it moved the link"
	assert_last_complete alpha "user script ($FORMAT): and is complete"
	changed="$(comm -23 <(echo "$before" | sort) <(checksums "$DIR"/alpha_2* | sort))"
	assert_eq "$changed" "" "user script ($FORMAT): no published file changes"
	si_check "user script ($FORMAT)"
done

# --- saves of live sessions with such names ---
for other in $CONFUSING_NAMES; do
	created="$(tmuxp new-session -d -P -F '#{session_id} #{session_name}' -s "$other" "exec sleep 60")"
	tmuxp kill-session -t "${created%% *}:"
	[ "${created#* }" = "$other" ] || { echo "  skip - this tmux does not keep the name $other"; continue; }
	label="save of $other"
	new_case alpha
	make_snapshot alpha 20200101T000000 text; point_last alpha "$made"
	before="$(everything)"
	fixture_session "$other"
	run A "$SAVE" quiet "$other"
	assert_last_complete "$other" "$label: complete"
	first="$(last_of "$other")"
	next_second
	new_word more
	say "$other:0.0" "$word"
	run A "$SAVE" quiet "$other"
	assert_contains "$(last_text "$other")" "$word" "$label: the next one is the latest"
	assert_last_complete "$other" "$label: and is complete"
	assert_file "$DIR/$first" "$label: the first one stays"
	assert_eq "$(everything | grep -E '^alpha_(last|20200101)')" "$before" "$label: alpha's files don't change"
	tmuxp kill-session -t "$other:"
	si_check "$label"
done

sourced="$(TMUX="$PLUGIN_TMUX" bash -uc 'CURRENT_DIR="$1"; source "$1/variables.sh"; source "$1/helpers.sh"
	persist_dir; _sanitize_session_for_path "a/b%"' - "$PLUGIN_DIR/scripts" 2>&1)"
assert_eq "$sourced" "$DIR"$'\n'"a%2Fb%25" "user script: both files can be sourced alone, with set -u"

staged_paths='snapshot_layout_file save; pane_contents_dir save; pane_contents_file save "a/b:0.1"'
staged() { run call "$WORK/call" eval "$1$staged_paths"; run_output call | sed 's,//*,/,g'; }
assert_eq "$(staged '')" "$(echo "$DIR/save/layout"$'\n'"$DIR/save/pane_contents/"$'\n'"$DIR/save/pane_contents/pane-a%2Fb:0.1" | sed 's,//*,/,g')" \
	"staged files: without a work folder as before"
paths="$(staged 'PERSIST_STAGING=/work/folder; ')"
assert_eq "$(echo "$paths" | grep -c '^/work/folder/')" "3" "staged files: in the work folder if there is one"
assert_contains "$paths" "/pane_contents/pane-a%2Fb:0.1" "staged files: same names in the work folder"

fixture_teardown
finish
