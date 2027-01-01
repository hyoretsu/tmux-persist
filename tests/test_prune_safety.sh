#!/usr/bin/env bash
# Pruning next to saves and scripts that move the link: it never deletes the latest
# snapshot, nor a file younger than an hour, whatever happens while it runs.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
assert_fixture_is_saved alpha
day=86400

snapshot() { make_snapshot alpha "$1" text "$2"; } # time-in-name seconds-ago; sets $made
limit() { tmuxp set -g @persist-max-snapshots "$1"; }
plain_prune() { plain_run P "$WORK/call" prune; }
assert_kept()    { local IFS=$'\n'; snapshot_files_exist "$1" && _ok "$2" || _ko "$2 (gone: $1)"; }       # snapshot label
assert_deleted() { local IFS=$'\n'; snapshot_files_gone "$1" && _ok "$2" || _ko "$2 (still there: $1)"; } # snapshot label
snapshot_files_exist() { local file; for file in $(files_of "$1"); do [ -e "$file" ] || return 1; done; }
snapshot_files_gone()  { local file; for file in $(files_of "$1"); do [ ! -e "$file" ] || return 1; done; }

for format in together separate; do
	use_format "$format"

	# --- age ---
	new_case
	limit 0
	snapshot 20200103T000000 $((30 * day)); latest="$made"
	snapshot 20200102T000000 $((20 * day)); older="$made"
	snapshot 20200101T000000 $day; recent="$made"
	point_last alpha "$latest"
	plain_prune
	assert_kept "$latest" "age ($format): the latest stays at any age"
	assert_eq "$(last_of alpha)|$(cat "$DIR/alpha_last.hash" 2>/dev/null)" "$latest|hash of $latest" "age ($format): link and hash stay"
	assert_deleted "$older" "age ($format): another old one goes, with its contents"
	assert_kept "$recent" "age ($format): a recent one stays"

	new_case
	snapshot 20200104T000000 0; point_last alpha "$made"
	snapshot 20200103T000000 $((6 * day)); six="$made"
	snapshot 20200102T000000 $((7 * day + day / 2)); seven="$made"
	snapshot 20200101T000000 $((9 * day)); nine="$made"
	tmuxp set -g @persist-delete-backup-after 20
	plain_prune
	assert_kept "$nine" "age ($format): the user's limit counts"
	tmuxp set -g @persist-delete-backup-after 7
	plain_prune
	assert_kept "$six" "age ($format): 6 days stays"
	assert_kept "$seven" "age ($format): 7.5 days stays"
	assert_deleted "$nine" "age ($format): 9 days goes"

	# --- number ---
	new_case
	limit 1
	snapshot 20200109T000000 $day; latest="$made"
	snapshot 20200108T000000 3480; young="$made"
	snapshot 20200107T000000 3780; hour="$made"
	snapshot 20200106T000000 -7200; future="$made"
	snapshot 20200105T000000 $((9 * day)); nine="$made"
	point_last alpha "$latest"
	plain_prune
	assert_kept "$latest" "number ($format): the latest stays"
	assert_kept "$young" "number ($format): 58 minutes stays"
	assert_kept "$future" "number ($format): a time in the future stays"
	assert_deleted "$hour" "number ($format): 63 minutes goes"
	assert_deleted "$nine" "number ($format): 9 days goes"

	limit 2
	for named in newest oldest; do
		new_case
		for i in 1 2 3 4 5; do snapshot "2020010${i}T000000" $day; done
		extension="${made##*.}"
		kept="alpha_20200104T000000.$extension alpha_20200105T000000.$extension "
		if [ "$named" = newest ]; then
			point_last alpha "alpha_20200105T000000.$extension"
		else
			point_last alpha "alpha_20200101T000000.$extension"
			kept="alpha_20200101T000000.$extension $kept"
		fi
		plain_prune
		assert_eq "$(session_snapshots alpha | tr '\n' ' ')" "$kept" "number ($format): the newest two and the latest stay, the link names the $named"
		assert_last_complete alpha "number ($format): complete, the link names the $named"
	done

	new_case
	for i in 1 2 3; do snapshot "2020010${i}T000000" $day; done
	for i in 4 5; do snapshot "2020010${i}T000000" 600; done
	extension="${made##*.}"
	point_last alpha "$made"
	plain_prune
	assert_eq "$(session_snapshots alpha | tr '\n' ' ')" "alpha_20200104T000000.$extension alpha_20200105T000000.$extension " \
		"number ($format): files younger than an hour count too"

	# --- a save runs in full while the prune is held at each of its calls in turn ---
	limit 1
	lost="" calls=0 unfinished=true
	while [ "$calls" -lt 60 ]; do
		next=$((calls + 1))
		new_case alpha
		snapshot 20200102T000000 $((9 * day)); old="$made"
		snapshot 20200101T000000 $((9 * day)); unrelated="$made"
		point_last alpha "$old"
		new_word new
		say alpha:0.0 "$word"
		si_audit "$DIR"
		si_hold call P before "#$next"
		start_prune P
		waiting=$SECONDS
		while [ ! -e "$SI_DIR/control/hold.call/reached" ] && ! _ended "$started" && [ $((SECONDS - waiting)) -le 10 ]; do
			sleep 0.02
		done
		if [ ! -e "$SI_DIR/control/hold.call/reached" ]; then
			si_drop call
			finish_run P
			unfinished=false
			break
		fi
		calls="$next"
		held="$(cat "$SI_DIR/control/hold.call/reached")"
		plain_run A "$SAVE" quiet alpha
		new="$(last_of alpha)"
		si_go call
		finish_run P
		snapshot_files_exist "$old" || lost="$lost; old one, held at call $next: $held"
		[ "$new" != "$old" ] && [ "$new" = "$(last_of alpha)" ] && snapshot_files_exist "$new" ||
			lost="$lost; new one, held at call $next: $held"
		plain_prune
		snapshot_files_gone "$unrelated" || lost="$lost; the unrelated one stays, held at call $next"
		si_check "save while a prune is held at call $next ($format)" | grep -v '  ok ' > "$WORK/faults"
		[ ! -s "$WORK/faults" ] || lost="$lost; $(head -1 "$WORK/faults")"
	done
	[ "$calls" -gt 0 ] && ! $unfinished && _ok "save while a prune is held ($format): at each of its calls" ||
		_ko "save while a prune is held ($format): at each of its calls ($calls)"
	assert_eq "${lost#; }" "" "save while a prune is held ($format): latest and old snapshot stay, the unrelated one goes"

	# The last round ended without a hold, so its log shows a whole prune. Between the
	# link and the deletion only the time of that file is read, in one call or several.
	order="$(si_log P | awk -v x="${unrelated%.*}" '
		$1 == "rm" && index($0, x) {
			print time ? "right" : two " > " one " > " $0
			exit
		}
		$1 == "date" { next }
		/^readlink .*alpha_last$/ { link = 1; time = 0 }
		/^(find|stat) / && index($0, x) { time = link }
		!/^readlink .*alpha_last$/ && !(/^(find|stat) / && index($0, x)) { link = time = 0 }
		{ two = one; one = $0 }')"
	assert_eq "$order" "right" "order ($format): before a deletion the link is read, then the time of that file"

	# --- the link moves to the other file right before the first deletion ---
	two_old_ones() {
		new_case
		limit 0
		snapshot 20200103T000000 $day; latest="$made"
		snapshot 20200102T000000 $((9 * day)); second="$made"
		snapshot 20200101T000000 $((9 * day)); first="$made"
		point_last alpha "$latest"
		si_hold deletion P before 'rm *alpha_2020*'
		start_prune P
		held_at deletion || { finish_run P; return 1; }
		case "$(cat "$SI_DIR/control/hold.deletion/reached")" in
			*"${first%.*}"*) other="$second" ;;
			*) other="$first" ;;
		esac
	}
	label="link moved during a prune ($format)"
	if two_old_ones; then
		point_last alpha "$other"
		si_go deletion
		finish_run P
		assert_kept "$other" "$label: the file it names now stays"
		assert_eq "$(last_of alpha)" "$other" "$label: the link stays"
	fi
	si_check "$label"

	label="latest deleted during a prune ($format)"
	if two_old_ones; then
		delete_snapshot "$latest"
		si_go deletion
		finish_run P
		assert_kept "$other" "$label: nothing more is deleted"
		assert_eq "$(si_log P | grep '^rm' | grep -c "${other%.*}")" "0" "$label: and nothing is tried"
		plain_prune
		assert_eq "$(last_of alpha) $(session_snapshots alpha)" "$other $other" "$label: the next prune repairs the link and deletes nothing"
		plain_prune
		assert_eq "$(last_of alpha) $(session_snapshots alpha)" "$other $other" "$label: the one after it deletes nothing either"
	fi
	si_check "$label"
done

# --- snapshots of both formats with the same time in the name ---
both_formats() { # seconds-ago
	new_case
	limit 0
	use_format separate; snapshot 20200102T000000 "$1"; layout_file="$made"
	use_format together; snapshot 20200102T000000 "$1"; archive="$made"
}
label="same time in both formats, the link names the .txt"
both_formats $day
limit 1
point_last alpha "$layout_file"
plain_prune
assert_deleted "$archive" "$label: the .tgz goes"
assert_kept "$layout_file" "$label: the .txt stays, with its contents file"
assert_last_complete alpha "$label: and is complete"
label="same time in both formats, the link names the .tgz"
both_formats $((9 * day))
point_last alpha "$archive"
plain_prune
assert_deleted "$layout_file" "$label: the .txt goes, with its contents file"
assert_last_complete alpha "$label: the .tgz stays"
label="same time in both formats, the link names a later one"
both_formats $((9 * day))
snapshot 20200103T000000 0
point_last alpha "$made"
plain_prune
assert_eq "$(all_files | grep alpha_20200102)" "" "$label: all three files go"

# --- sessions whose files look like snapshots of alpha ---
for format in together separate; do
	use_format "$format"
	limit 2
	for other in $CONFUSING_NAMES; do
		label="prune next to $other ($format)"
		borrow_panes alpha "$other"
		new_case
		for name in alpha "$other"; do
			for i in 1 2 3; do make_snapshot "$name" "2020010${i}T000000" text $day; done
			point_last "$name" "$made"
			touch -h -t 202001010000 "$DIR/${name}_last"
			touch_days_ago 1 "$DIR/${name}_last.hash"
		done
		extension="${made##*.}"
		plain_prune
		for name in alpha "$other"; do
			assert_eq "$(session_snapshots "$name" | tr '\n' ' ')" "${name}_20200102T000000.$extension ${name}_20200103T000000.$extension " \
				"$label: the newest two of $name stay, the third goes"
			assert_eq "$(last_of "$name")|$(cat "$DIR/${name}_last.hash" 2>/dev/null)" \
				"${name}_20200103T000000.$extension|hash of ${name}_20200103T000000.$extension" "$label: link and hash of $name stay"
			assert_last_complete "$name" "$label: the latest of $name is complete"
		done
	done
done

# --- a whole prune while a save is held ---
use_format separate
limit 1
for place in refresh state answer compare switch switched; do
	label="prune while a save is held at: $place"
	new_case alpha
	snapshot 20200102T000000 $((9 * day)); old="$made"
	snapshot 20200101T000000 $((9 * day)); unrelated="$made"
	point_last alpha "$old"
	new_word new
	say alpha:0.0 "$word"
	si_audit "$DIR"
	if hold_save "$place"; then
		run_prune P
		release_save
		new="$(last_of alpha)"
		assert_kept "$old" "$label: the old one stays"
		assert_contains "$(last_text alpha)" "$word" "$label: the new one is the latest"
		assert_last_complete alpha "$label: and is complete"
		plain_prune
		assert_deleted "$unrelated" "$label: an unrelated one goes"
	else
		finish_run A
	fi
	si_check "$label"
done

fixture_teardown
finish
