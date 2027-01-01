#!/usr/bin/env bash
# Publishing a snapshot: a published file never changes, a file appears under its final
# name only when complete, a failed save keeps the latest snapshot, and "unchanged" is
# decided by the files, not by the hash alone.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
fixture_pane alpha 0 1
assert_fixture_is_saved alpha

no_hard_links() { si_fail "$1" 'ln [!-]*' fail; si_fail "$1" 'ln -- *' fail; } # run
count() { session_snapshots "$1" | wc -l | tr -d ' '; }

# Contents files that belong to no layout.
orphans() {
	local file
	for file in "$DIR"/*_pane_contents.tgz; do
		[ -e "$file" ] && [ ! -e "${file%_pane_contents.tgz}.txt" ] && echo "${file##*/}"
	done
}

# An action for the calls of "date": it takes the names of the current and of the next
# second, with the files that $1 names. So whenever a save asks for the time, the name
# it gets is taken already.
take_names_at_date() { # "layout contents" | "layout" | "contents" | "empty"
	local layout=".tgz" kinds="$1"
	[ "$FORMAT" = separate ] && layout=".txt"
	cat > "$WORK/take" <<EOF
[ "\$*" = "+%Y%m%dT%H%M%S" ] || exit 0
take() { [ -e "\$1" ] || { printf '%s' "\$2" > "\$1"; echo "\$1" >> "$WORK/taken"; }; }
now=\$((\$("\$SI_REAL_date" +%s) - 7200))
for second in \$now \$((now + 1)); do
	name="\$("\$SI_REAL_date" -r "\$second" "\$1" 2>/dev/null)" && [ "\$("\$SI_REAL_date" -r 0 +%s 2>/dev/null)" = 0 ] ||
		name="\$("\$SI_REAL_date" -d "@\$second" "\$1")"
	case "$kinds" in *layout*) take "$DIR/alpha_\$name$layout" taken ;; esac
	case "$kinds" in *contents*) take "$DIR/alpha_\${name}_pane_contents.tgz" taken ;; esac
	case "$kinds" in empty) take "$DIR/alpha_\$name$layout" "" ;; esac
done
EOF
	: > "$WORK/taken"
	si_clock names -7200
	si_act A before 'date *' "$WORK/take" 2
}
name_time='s/.*_\([0-9]\{8\}T[0-9]\{6\}\)[_.].*/\1/' # of a snapshot, for sed
assert_names_were_taken() { # label
	local file bytes="" added="" last_taken new
	while IFS= read -r file; do
		cmp -s "$file" "$WORK/expected-bytes" || bytes="$bytes ${file##*/}"
		file="$(contents_file "$file")"
		[ "$FORMAT" = together ] || [ ! -e "$file" ] || grep -qxF "$file" "$WORK/taken" || added="$added ${file##*/}"
	done < "$WORK/taken"
	[ -s "$WORK/taken" ] && _ok "$1: names are taken" || _ko "$1: names are taken"
	assert_eq "$bytes" "" "$1: the taken files keep their bytes"
	assert_eq "$added" "" "$1: no taken layout gets a contents file"
	assert_last_complete alpha "$1: saved under another name"
	new="$(last_of alpha)"
	last_taken="$(sed "$name_time" "$WORK/taken" | sort | tail -1)"
	[[ "$(echo "$new" | sed "$name_time")" > "$last_taken" ]] && _ok "$1: a later name" || _ko "$1: a later name ($new, taken: $last_taken)"
	new="$(orphans | while IFS= read -r file; do grep -q "/$file\$" "$WORK/taken" || echo "$file"; done)"
	assert_eq "$new" "" "$1: no contents file without a layout"
	si_check "$1"
}
taken_names() { # kinds label [no-links]
	new_case alpha
	new_word new
	say alpha:0.0 "$word"
	printf taken > "$WORK/expected-bytes"
	[ "$1" != empty ] || : > "$WORK/expected-bytes"
	[ -z "$3" ] || no_hard_links A
	take_names_at_date "$1"
	run A "$SAVE" quiet alpha
	assert_names_were_taken "$2"
}

# --- names that exist already ---
use_format together
taken_names layout "name taken (together)"
taken_names layout "name taken, no hard links (together)" no-links
use_format separate
taken_names "layout contents" "both names taken (separate)"
taken_names contents "only the contents name taken (separate)"
taken_names layout "only the layout name taken (separate)"
taken_names empty "0-byte file with the name (separate)"
taken_names "layout contents" "both names taken, no hard links (separate)" no-links
taken_names layout "only the layout name taken, no hard links (separate)" no-links

# --- two saves in one second, one with contents and one without ---
epoch_of() { # <session>_<time>.<extension>
	local time="${1##*_}"; time="${time%.*}"
	date -j -f %Y%m%dT%H%M%S "$time" +%s 2>/dev/null ||
		date -d "${time:0:4}-${time:4:2}-${time:6:2} ${time:9:2}:${time:11:2}:${time:13:2}" +%s
}
new_case alpha
new_word first
say alpha:0.0 "$word"
run A "$SAVE" quiet alpha
first="$(last_of alpha)"
before="$(snapshot_checksums "$first")"
cat > "$WORK/same-second" <<EOF
[ "\$*" = "+%Y%m%dT%H%M%S" ] || exit 0
echo \$(($(epoch_of "$first") - \$("\$SI_REAL_date" +%s))) > "$SI_DIR/control/clock.names"
EOF
si_act B before 'date *' "$WORK/same-second" 2
new_word second
say alpha:0.0 "$word"
tmuxp set -g @persist-capture-pane-contents off
run B "$SAVE" quiet alpha
tmuxp set -g @persist-capture-pane-contents on
second="$(last_of alpha)"
assert_ne "$second" "$first" "same second: another name"
assert_eq "$(count alpha)" "2" "same second: two snapshots"
assert_eq "$(snapshot_checksums "$first")" "$before" "same second: the first pair does not change"
listed="$(tar tzf "$DIR/$(contents_file "$second")" 2>/dev/null)"
assert_eq "$? $(echo "$listed" | grep -c pane-)" "0 0" "same second: the save without contents has an empty archive"
si_check "same second"

# --- without hard links, a name is reserved before the archive is moved onto it ---
reserved() { # gate file-pattern label
	local name
	name="$(sed 's/.* //' "$SI_DIR/control/hold.$1/reached")"
	case "${name##*/}" in $2) ;; *) _ko "$3: held at the wrong call ($name)"; return ;; esac
	[ -f "$name" ] && [ ! -s "$name" ] && _ok "$3: reserved by an empty file" || _ko "$3: reserved by an empty file"
}
time_pattern='????????T??????'
for format in together separate; do
	use_format "$format"
	new_case alpha
	no_hard_links A
	label="no hard links ($format)"
	if [ "$format" = together ]; then
		si_hold moved A before "mv *alpha_$time_pattern.tgz"
		start_run A "$SAVE" quiet alpha
		held_at moved && { reserved moved "alpha_$time_pattern.tgz" "$label"; si_go moved; }
	else
		si_hold moved A before "mv *alpha_${time_pattern}_pane_contents.tgz"
		start_run A "$SAVE" quiet alpha
		if held_at moved; then
			reserved moved "alpha_${time_pattern}_pane_contents.tgz" "$label, contents"
			next_gate moved second A before "mv *alpha_$time_pattern.txt" &&
				{ reserved second "alpha_$time_pattern.txt" "$label, layout"; si_go second; }
		fi
	fi
	finish_run A
	assert_last_complete alpha "$label: saved"
	assert_eq "$(find "$DIR" -name 'alpha_*' -size 0)" "" "$label: no empty file is left"
	si_check "$label"
done

# --- nothing under a final name before it is complete ---
cat > "$WORK/half-written" <<'EOF'
next=false
for argument in "$@"; do
	$next && { case "$argument" in -) ;; *) printf 0123456789 > "$argument" ;; esac; exit 0; }
	case "$argument" in *f) next=true ;; esac
done
EOF
for format in together separate; do
	use_format "$format"
	label="held while archiving ($format)"
	new_case alpha
	make_snapshot alpha 20200101T000000 old; old="$made"; point_last alpha "$old"
	before="$(all_files | grep '^alpha_2')"
	si_act A before 'tar c*' "$WORK/half-written"
	si_hold archive A before 'tar c*'
	start_run A "$SAVE" quiet alpha
	if held_at archive; then
		assert_eq "$(all_files | grep '^alpha_2')" "$before" "$label: no new file"
		assert_eq "$(last_of alpha)" "$old" "$label: the link names the old snapshot"
		if [ "$format" = separate ]; then
			if next_gate archive contents A after "ln *_pane_contents.tgz"; then
				assert_eq "$(count alpha)" "1" "held after the contents: no new layout yet"
				assert_eq "$(orphans | wc -l | tr -d ' ')" "1" "held after the contents: they are there"
				assert_eq "$(last_of alpha)" "$old" "held after the contents: the link names the old snapshot"
				si_go contents
			fi
		else
			si_go archive
		fi
	fi
	finish_run A
	assert_last_complete alpha "$label: complete in the end"
	si_check "$label"
done

# --- a step fails ---
modes="quiet manual"
failing_step() { # seconds-ago label fault
	local age="$1" label="$2" mode old before; shift 2
	for mode in $modes; do
		if [ "$mode" = quiet ]; then use_format together; else use_format separate; fi
		new_case alpha
		[ "$mode" = quiet ] || set_state alpha unfinished
		make_snapshot alpha 20200101T000000 old "$age"; old="$made"; point_last alpha "$old"
		before="$(snapshot_checksums "$old") $(cat "$DIR/alpha_last.hash")"
		new_word new
		say alpha:0.0 "$word"
		"$@"
		if [ "$mode" = quiet ]; then run A "$SAVE" quiet alpha; else run A "$SAVE" alpha; fi
		assert_eq "$(last_of alpha)" "$old" "$label, $mode: the link names the old snapshot"
		assert_eq "$(snapshot_checksums "$old") $(cat "$DIR/alpha_last.hash")" "$before" "$label, $mode: the old snapshot and the hash do not change"
		if [ "$mode" = quiet ]; then
			assert_eq "$RUN_STATUS" "0" "$label, $mode: exit code"
			assert_contains "$(run_errors A)" "alpha" "$label, $mode: stderr names the session"
		else
			assert_contains "$(run_messages A | grep 'not saved')" "alpha" "$label, $mode: the message names the session"
			assert_eq "$(state_of alpha)" "unfinished" "$label, $mode: the state stays"
		fi
		si_check "$label, $mode"
		[ "$mode" = quiet ] || continue
		plain_run B "$SAVE" quiet alpha
		assert_contains "$(last_text alpha)" "$word" "$label, $mode: the next save works"
	done
}
archive_fails()   { si_fail A 'tar c*' fail; }
archive_partial() { si_fail A 'tar c*' partial; }
no_publishing()   { no_hard_links A; si_fail A "mv *alpha_$time_pattern*" fail; }
no_switch()       { si_fail A 'mv *alpha_last' fail; }
refresh_fails()   { si_fail A 'touch *alpha_20200101T000000*' fail; }
refresh_lies()    { si_fail A 'touch *alpha_20200101T000000*' nothing; }
contents_refresh_fails() { si_fail A 'touch *alpha_20200101T000000_pane_contents.tgz*' fail; }
contents_refresh_lies()  { si_fail A 'touch *alpha_20200101T000000_pane_contents.tgz*' nothing; }
failing_step 0 "archiving fails" archive_fails
failing_step 0 "archiving fails halfway" archive_partial
failing_step 0 "publishing fails" no_publishing
failing_step 0 "switching the link fails" no_switch
# Nine days old: a save that only thinks it has refreshed it is noticed.
failing_step 777600 "refreshing the old snapshot fails" refresh_fails
failing_step 777600 "refreshing the old snapshot does nothing" refresh_lies
modes=manual # in the separate format
failing_step 777600 "refreshing the old contents file fails" contents_refresh_fails
failing_step 777600 "refreshing the old contents file does nothing" contents_refresh_lies

# --- unchanged? ---
# A snapshot that the plugin made, under an old name, so that a new one never gets the
# same name. The session does not change after it, except in the last row.
pack_kept() {
	if [ "$FORMAT" = separate ]; then
		cp "$WORK/kept/layout" "$DIR/$kept"
		tar czf "$DIR/$(contents_file "$kept")" -C "$WORK/kept" ./pane_contents
	else
		tar czf "$DIR/$kept" -C "$WORK/kept" ./layout ./pane_contents
	fi
}
unchanged_row() { # label old|new change...
	local label="$1 ($FORMAT)" expected="$2"; shift 2
	new_case alpha
	unpack_for_test "$WORK/keep/$kept" "$WORK/kept"
	cp "$WORK/keep/"alpha_2* "$DIR/"
	point_last alpha "$kept"
	cp "$WORK/keep/hash" "$DIR/alpha_last.hash"
	"$@"
	plain_run A "$SAVE" quiet alpha
	if [ "$expected" = old ]; then
		assert_eq "$(last_of alpha) $(count alpha)" "$kept 1" "$label: no new snapshot"
		local IFS=$'\n'
		assert_recent "$label: its time is refreshed" $(files_of "$kept")
	else
		assert_eq "$(count alpha)" "2" "$label: a new snapshot"
		assert_ne "$(last_of alpha)" "$kept" "$label: the link names the new one"
		assert_last_complete alpha "$label: the new one is complete"
	fi
}
nothing()           { age_snapshot "$kept" 259200; }
no_hash()           { rm "$DIR/alpha_last.hash"; }
other_hash()        { echo "0123456789012345678901234567890123456789" > "$DIR/alpha_last.hash"; }
other_contents()    { echo changed >> "$WORK/kept/pane_contents/pane-alpha:0.0"; pack_kept; }
pane_missing()      { grep -v '^pane	alpha	0	[01]	:[^	]*	1	' "$WORK/kept/layout" > "$WORK/layout"; cp "$WORK/layout" "$WORK/kept/layout"; pack_kept; }
truncated()         { damage_snapshot "$kept"; }
contents_missing()  { rm "$DIR/$(contents_file "$kept")"; }
text_changed()      { new_word new; say alpha:0.0 "$word"; }
for format in together separate; do
	use_format "$format"
	new_case alpha
	remove_own "$WORK/keep"
	mkdir "$WORK/keep"
	run A "$SAVE" quiet alpha
	name="$(last_of alpha)"
	kept="alpha_20200101T000000.${name##*.}"
	cp "$DIR/$name" "$WORK/keep/$kept"
	[ "$format" = together ] || cp "$DIR/$(contents_file "$name")" "$WORK/keep/$(contents_file "$kept")"
	cp "$DIR/alpha_last.hash" "$WORK/keep/hash"
	unchanged_row "nothing changed" old nothing
	unchanged_row "no hash" new no_hash
	unchanged_row "hash of another snapshot" new other_hash
	unchanged_row "right hash, other contents" new other_contents
	unchanged_row "right hash, a pane missing in the layout" new pane_missing
	unchanged_row "right hash, truncated archive" new truncated
	[ "$format" = together ] || unchanged_row "right hash, no contents file" new contents_missing
	unchanged_row "text changed" new text_changed
done

# --- a name that looks like an option, and one of 230 bytes: a snapshot still fits into
# the 255 bytes of a file name, but the name of a contents file would not ---
use_format together
for name in -x "$(printf 'n%.0s' {1..230})"; do
	label="session ${name:0:5}, ${#name} bytes"
	new_case
	fixture_session "$name"
	plain_run A "$SAVE" quiet "$name"
	assert_last_complete "$name" "$label: the first save is complete"
	next_second
	new_word new
	say "$name:0.0" "$word"
	plain_run A "$SAVE" quiet "$name"
	assert_eq "$(count "$name")" "2" "$label: two snapshots"
	assert_contains "$(last_text "$name")" "$word" "$label: the link names the second"
	assert_last_complete "$name" "$label: complete"
done

fixture_teardown
finish
