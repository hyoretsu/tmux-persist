if [ -d "$HOME/.tmux/persist" ]; then
        default_persist_dir="$HOME/.tmux/persist"
elif [ -d "$HOME/.tmux/resurrect" ]; then
        # legacy tmux-resurrect directory, used if no persist dir exists yet
        default_persist_dir="$HOME/.tmux/resurrect"
elif [ -d "${XDG_DATA_HOME:-$HOME/.local/share}/tmux/resurrect" ]; then
        default_persist_dir="${XDG_DATA_HOME:-$HOME/.local/share}"/tmux/resurrect
else
        default_persist_dir="${XDG_DATA_HOME:-$HOME/.local/share}"/tmux/persist
fi
persist_dir_option="@persist-dir"

SUPPORTED_VERSION="3.2"
_PERSIST_DIR=""

d=$'\t'

# helper functions
# Prints an option's value, or the default if it is unset. Also prints the default,
# but fails, if tmux could not be asked.
get_tmux_option() {
	local option="$1"
	local default_value="$2"
	local option_value status=0
	option_value="$(tmux show-option -gqv "$option")" || status=1
	if [ -z "$option_value" ]; then
		# Backward compatibility: honor the old tmux-resurrect option name
		# (e.g. @resurrect-dir) when its @persist- equivalent is unset.
		case "$option" in
			@persist-*) option_value="$(tmux show-option -gqv "@resurrect-${option#@persist-}")" || status=1 ;;
		esac
	fi
	if [ -z "$option_value" ]; then
		echo "$default_value"
	else
		echo "$option_value"
	fi
	return "$status"
}

# Ensures a message is displayed for 5 seconds in tmux prompt.
# Does not override the 'display-time' tmux option. Returns whether a client was
# there to show the message. The exit status of display-message alone does not tell:
# it can be 0 without any client.
# $2 (display_duration) is optional.
# The message is shown literally, so it may contain session names: tmux would
# otherwise run a "#(cmd)" in it.
display_message() {
	local message="${1//\#/##}"
	message="${message//%/%%}"
	local display_duration="${2:-5000}" status=1

	# saves user-set 'display-time' option
	local saved_display_time=$(get_tmux_option "display-time" "750")

	# sets message display time to 5 seconds
	tmux set-option -gq display-time "$display_duration"

	# displays message
	local clients="$(tmux list-clients 2>/dev/null)"
	tmux display-message "$message" 2>/dev/null && [ -n "$clients" ] && status=0

	# restores original 'display-time' value
	tmux set-option -gq display-time "$saved_display_time"

	return "$status"
}


supported_tmux_version_ok() {
	$CURRENT_DIR/check_tmux_version.sh "$SUPPORTED_VERSION"
}

# Creates the persist dir if needed. Its mode is set to 0700 only when the plugin
# just created it or it is a default location: an existing dir set by the user
# (or a symlink's target) may be shared, so it is left alone. The files inside
# are private either way, see the "umask 077" uses. (tmux-resurrect#561)
ensure_persist_dir() {
	local dir="$(persist_dir)"
	if [ ! -d "$dir" ]; then
		mkdir -p "$dir"
	elif [ -L "$dir" ] || [ -n "$(get_tmux_option "$persist_dir_option" "")" ]; then
		return
	fi
	chmod 0700 "$dir"
}

remove_first_char() {
	echo "$1" | cut -c2-
}

# "exec" flag that makes a restored pane's shell a login shell, so login files
# (~/.zprofile, ~/.bash_profile, ...) are sourced. tmux runs the "exec" itself
# with default-shell, and only bash and zsh support "exec -l": in other shells it
# is an error that kills the pane, so they get no flag. (tmux-resurrect#497)
login_shell_opt() {
	case "$(basename "$1")" in
		bash|zsh) echo "-l " ;;
	esac
}

capture_pane_contents_option_on() {
	local option="$(get_tmux_option "$pane_contents_option" "$default_pane_contents")"
	[ "$option" == "on" ]
}

# Strips trailing lines that are only escape sequences and/or whitespace (e.g.
# the blank prompt redraw left after exiting a shell with Ctrl-d). Lines that are
# kept keep their escapes; interior blank lines are preserved.
strip_trailing_blank_lines() {
	awk -v esc="$(printf '\033')" '
		function visible(s) {
			gsub(esc "\\[[0-9;?]*[ -/]*[@-~]", "", s)   # CSI escapes (colors, cursor moves)
			gsub(esc "\\][^\007]*\007", "", s)           # OSC escapes (e.g. window titles)
			gsub(/[ \t]+$/, "", s)
			return s
		}
		{ lines[NR] = $0; if (visible($0) != "") last = NR }
		END { for (i = 1; i <= last; i++) print lines[i] }
	'
}

# Like strip_trailing_blank_lines, but also drops the trailing idle shell prompt.
# A restored pane runs "cat <file>; exec <shell>": the shell redraws its own
# prompt, so any prompt left in the captured file shows up as a duplicate above
# the live one. Worse, the saved prompts arrive on restore as the *output* of that
# cat - so the next capture re-saves them as scrollback and they pile up into a
# tall stack of identical empty prompts that never goes away (a multi-line prompt
# like starship's box just looked like a growing run of blank lines).
#
# Lines are compared by their letters only (see key()): nothing about a specific
# prompt theme is hardcoded - box-drawing glyphs, the prompt symbol, padding and
# the clock are all disregarded, so this works for any prompt, not just starship.
#
# Phase A takes the bottom prompt block as a template and peels off every copy of
# it stacked above:
#   * the block height H is the trailing run of non-blank lines when that run is
#     blank-bounded and no taller than a prompt (MAXH); else the shortest period
#     (1..MAXP) the run repeats with (an already-stacked capture); else 1.
#   * the template is the letter-key of each of those H lines.
#   then drop trailing blocks (skipping blank separators) whose keys match the
#   template, walking up until a block doesn't match. An empty prompt has an empty
#   input-line key; a prompt carrying a no-output command (e.g. "touch a.txt")
#   keeps that command in its key, so it differs and is never erased.
# Phase B then collapses any multi-line prompt stack newly exposed underneath -
# a run that is fully periodic with period >=2 and at least two repeats. This is
# what heals a stack left under a bash "exit" line after a Ctrl-d/EOF, where the
# extra line keeps phase A's template from matching the stack directly.
# Requiring a multi-line repeat (>=2 distinct keys) keeps output safe: a numbered
# list ("out-1", "out-2", ...) has one repeating key and so is never collapsed.
# Call this when the pane's trailing content is a prompt (see pane_prompt_at_bottom).
strip_trailing_prompt() {
	awk -v esc="$(printf '\033')" -v MAXP=6 -v MAXH=4 '
		function visible(s) {
			gsub(esc "\\[[0-9;?]*[ -/]*[@-~]", "", s)
			gsub(esc "\\][^\007]*\007", "", s)
			gsub(/[ \t]+$/, "", s)
			return s
		}
		# Per-line key: the letters only. Box-drawing, the prompt glyph, spaces and
		# the clock are dropped, so two empty prompts compare equal despite a varying
		# clock or a flaky right border - but a prompt with a typed command (whose
		# output was empty, e.g. "touch a.txt") keeps that command in its key and so
		# is NOT mistaken for an empty prompt to be peeled.
		function key(s,  v) { v = visible(s); gsub(/[^a-zA-Z]/, "", v); return v }
		{ lines[NR] = $0; kk[NR] = key($0); if (visible($0) != "") last = NR }
		END {
			if (last < 1) exit                              # nothing but blanks

			# trailing run of non-blank lines, and whether a blank line bounds it.
			run0 = last
			while (run0 > 1 && visible(lines[run0 - 1]) != "") run0--
			runlen = last - run0 + 1

			# height H of the bottom prompt block.
			period = 0
			for (h = 1; h <= MAXP && h < runlen; h++) {
				ok = 1
				for (k = 0; k < h; k++) {
					a = last - k; b = last - h - k
					if (b < run0 || kk[a] != kk[b]) { ok = 0; break }
				}
				if (ok) { period = h; break }
			}
			if (run0 > 1 && runlen <= MAXH) H = runlen       # blank-bounded single prompt
			else if (period > 0) H = period                  # already-stacked capture
			else H = 1                                       # lone/one-line prompt

			# template = letter-key of each line of the bottom block.
			for (i = 0; i < H; i++) tmpl[i] = kk[last - i]

			# Phase A: peel every trailing block whose letter-keys match the template.
			while (1) {
				while (last >= 1 && visible(lines[last]) == "") last--   # skip blank separators
				if (last < H) break
				m = 1
				for (i = 0; i < H; i++) if (kk[last - i] != tmpl[i]) { m = 0; break }
				if (!m) break
				last -= H
			}

			# Phase B: collapse any multi-line prompt stack now exposed (fully
			# periodic, period >=2, at least two repeats).
			while (1) {
				while (last >= 1 && visible(lines[last]) == "") last--
				if (last < 1) break
				r0 = last
				while (r0 > 1 && visible(lines[r0 - 1]) != "") r0--
				rl = last - r0 + 1
				p = 0
				for (h = 2; h <= MAXP && h * 2 <= rl; h++) {
					ok = 1
					for (k = 0; k < rl - h; k++) {
						if (kk[last - k] != kk[last - h - k]) { ok = 0; break }
					}
					# require >=2 distinct keys in one period, so a run of same-prefix
					# output ("out-1", "out-2", ...) is not mistaken for a stack; a real
					# multi-line prompt varies (e.g. box top "system" vs empty input).
					if (ok) {
						delete seen; distinct = 0
						for (k = 0; k < h; k++) if (!(kk[last - k] in seen)) { seen[kk[last - k]] = 1; distinct++ }
						if (distinct < 2) ok = 0
					}
					if (ok) { p = h; break }
				}
				if (p == 0) break
				last = r0 - 1
			}

			for (j = 1; j <= last; j++) print lines[j]
			# If real content survived, leave one blank line after it so the prompt
			# the restored shell redraws sits below a gap instead of jammed against
			# the last line of output.
			if (last >= 1) print ""
		}
	'
}

files_differ() {
	! cmp -s "$1" "$2"
}

get_grouped_sessions() {
	local grouped_sessions_dump="$1"
	export GROUPED_SESSIONS="${d}$(echo "$grouped_sessions_dump" | cut -f2 -d"$d" | tr "\\n" "$d")"
}

is_session_grouped() {
	local session_name="$1"
	[[ "$GROUPED_SESSIONS" == *"${d}${session_name}${d}"* ]]
}

# tmux gives a session created without an explicit name (e.g. plain `tmux` or
# `tmux new`) a name equal to its own internal session_id counter (tmux's
# session.c: name = str(id)). That id is a server-lifetime, monotonic,
# never-reused counter, exposed as #{session_id} (formatted "$N") - so
# comparing the name against the session's OWN id is a far more reliable
# signal than pattern-matching the name alone: it's exact for genuine
# auto-naming, and only false-positives if a user's chosen numeric name
# happens to equal that specific session's hidden counter value - only
# plausible for small numbers early in a server's life.
# A deliberately-named port/year/ticket number (e.g. "8080", "2026") can't
# coincidentally collide with an unrelated internal counter like that.
is_session_unnamed() {
	local session_name="$1"
	[[ "$session_name" =~ ^[0-9]+$ ]] || return 1
	# Looked up in the full list: as a target, a bare number can also mean a window
	# or pane of the current session. If the list fails, the session gets saved.
	tmux list-sessions -F '#{session_id} #{session_name}' 2>/dev/null |
		\grep -qxF "\$$session_name $session_name"
}

# pane content file helpers

# A snapshot stores a session's layout and (optionally) its pane contents. Two
# on-disk formats share one interface, selected by @persist-snapshot-format:
#   together  - one file: "<session>_<timestamp>.tgz" holding ./layout and
#               ./pane_contents/
#   separate  - "<session>_<timestamp>.txt" (layout) plus a companion
#               "<session>_<timestamp>_pane_contents.tgz" (pane contents)
# Each save and restore works in a folder of its own, PERSIST_STAGING, with a ./layout
# file and a ./pane_contents/ dir; only the snapshot_* functions know the format.
# Restore detects it from the files, so a snapshot saved either way always restores.

_SNAPSHOT_FORMAT=""
snapshot_format() {
	if [ -n "$_SNAPSHOT_FORMAT" ]; then
		echo "$_SNAPSHOT_FORMAT"
	else
		get_tmux_option "$snapshot_format_option" "$default_snapshot_format"
	fi
}

# File extension of the primary snapshot file for a new save.
snapshot_extension() {
	if [ "$(snapshot_format)" = "separate" ]; then echo "txt"; else echo "tgz"; fi
}

snapshot_layout_file() {
	# $1 = save | restore
	echo "${PERSIST_STAGING:-$(persist_dir)/$1}/layout"
}

# Companion pane-contents file for a separate-format snapshot, derived from the
# primary file path: "<...>_<ts>.txt" -> "<...>_<ts>_pane_contents.tgz". Prints nothing
# for a ".tgz": a file with that name belongs to a ".txt" of the same second.
snapshot_companion_file() {
	[[ "$1" == *.tgz ]] || echo "${1%.*}_pane_contents.tgz"
}

# Per-session sidecar storing the content hash of the latest snapshot, sibling
# to the "<session>_last" symlink (e.g. "<session>_last.hash"). Used to skip
# writing duplicate snapshots when content is unchanged.
snapshot_hash_file() {
	echo "$(last_session_file "$1").hash"
}

# Reads stdin and prints a content hash. Prefers sha1sum, then shasum (macOS),
# falling back to POSIX cksum so the suite has no hard dependency on coreutils.
hash_stdin() {
	if command -v sha1sum >/dev/null 2>&1; then
		sha1sum | cut -d' ' -f1
	elif command -v shasum >/dev/null 2>&1; then
		shasum | cut -d' ' -f1
	else
		cksum | cut -d' ' -f1
	fi
}

# Content hash of a staging tree (./layout + ./pane_contents/). Independent of
# file mtimes and pane-file order, so identical session state hashes identically
# across saves. Pane filenames are folded in so a pane remap counts as a change.
snapshot_content_hash() {
	local staging="$1"
	{
		printf 'layout\0'
		cat "$staging/layout" 2>/dev/null
		printf '\0'
		if [ -d "$staging/pane_contents" ]; then
			find "$staging/pane_contents" -type f 2>/dev/null | LC_ALL=C sort |
				while IFS= read -r f; do
					printf '%s\0' "${f#"$staging"/}"
					cat "$f"
					printf '\0'
				done
		fi
	} | hash_stdin
}

# True if the file exists and its time is at most $2 minutes ago, or in the future.
changed_within() {
	[ -n "$(find "$1" ! -mmin "+$2" 2>/dev/null)" ]
}

# Unpacks a snapshot file into a folder. Fails if it is damaged or has no session.
# Older versions wrote no companion for a session without pane contents.
snapshot_unpack() { # file folder
	local companion="$(snapshot_companion_file "$1")"
	case "$1" in
		*.tgz) tar xzf "$1" -C "$2" ;;
		*) cp "$1" "$2/layout" && { [ ! -e "$companion" ] || tar xzf "$companion" -C "$2"; } ;;
	esac 2>/dev/null && \grep -qE "^(pane|grouped_session)${d}" "$2/layout" 2>/dev/null || return 1
}

# True if snapshot_unpack only failed for lack of space.
snapshot_readable() { # file
	local companion="$(snapshot_companion_file "$1")"
	case "$1" in
		*.tgz) tar xzOf "$1" >/dev/null && tar xzOf "$1" ./layout ;;
		*) { [ ! -e "$companion" ] || tar xzOf "$companion" >/dev/null; } && cat "$1" ;;
	esac 2>/dev/null | \grep -qE "^(pane|grouped_session)${d}"
}

# Protects a snapshot from pruning for the next hour, by its time. Fails if that did
# not work or the snapshot is gone.
snapshot_refresh() { # file
	local companion="$(snapshot_companion_file "$1")"
	touch -c "$1" ${companion:+"$companion"} 2>/dev/null && changed_within "$1" 10 &&
		{ [ ! -e "$companion" ] || changed_within "$companion" 10; }
}

# Prints a session's snapshot files, newest first by the time in the name. The exact
# glob excludes the "_pane_contents.tgz" companions, and a session named "a" is never
# confused with "a_b" or "a_20260101T000000.b".
session_snapshots() {
	shopt -s nullglob
	local prefix="$(persist_dir)/$(_sanitize_session_for_path "$1")_"
	local -a snapshots=( "$prefix"????????T??????.tgz "$prefix"????????T??????.txt )
	[ "${#snapshots[@]}" -eq 0 ] || printf '%s\n' "${snapshots[@]}" | sort -r
}

# Prints the existing snapshot file that the session's "last" link names, or fails.
last_target() {
	local target
	target="$(readlink "$(last_session_file "$1")")" && [ -e "$(persist_dir)/$target" ] &&
		echo "$(persist_dir)/$target"
}

# Prints the session's latest snapshot file, or fails if it has none. If "last" names a
# missing file, it is first pointed at the newest complete snapshot, or removed if
# there is none. If that one can't be unpacked for lack of space, nothing changes.
# Someone else can set it meanwhile, which then counts.
snapshot_last() {
	local session="$1" last="$(last_session_file "$1")" work chosen="" no_space="" snapshot
	last_target "$session" && return
	[ -L "$last" ] || return
	work="$(mktemp -d "$(persist_dir)/.save.XXXXXX")" || return
	while IFS= read -r snapshot; do
		mkdir "$work/unpacked"
		if snapshot_unpack "$snapshot" "$work/unpacked"; then
			chosen="$snapshot"
		elif snapshot_readable "$snapshot"; then
			no_space="true"
		fi
		rm -r "$work/unpacked"
		[ -z "$chosen$no_space" ] || break
	done < <(session_snapshots "$session")
	if [ -z "$chosen" ]; then
		last_target "$session" || { [ -n "$no_space" ] || rm -f "$last" "$last.hash"; false; }
	elif snapshot_refresh "$chosen" && ln -s -- "$(basename "$chosen")" "$work/last"; then
		last_target "$session" || { mv -f "$work/last" "$last" && echo "$chosen"; }
	else
		false
	fi
	local status=$?
	rm -r "$work"
	return "$status"
}

# Gives a complete file its final name. Fails if the name is taken.
publish_file() { # file name
	ln "$1" "$2" 2>/dev/null && return
	# The name is taken, or there are no hard links here: then reserve it first.
	( set -C; : > "$2" ) 2>/dev/null || return
	mv -f "$1" "$2" || { rm -f "$2"; return 1; }
}

# Publishes the staged files of snapshot_create under the first free second, and sets
# its "primary" and "companion". The companion comes first, so a layout never lacks it.
publish_staged() {
	local i
	for i in {1..100}; do
		primary="$(session_file_path "$session")"
		companion="$(snapshot_companion_file "$primary")"
		ln -fs -- "$(basename "$primary")" "$staging/last" || return
		if [ "$_SNAPSHOT_FORMAT" != "separate" ]; then
			publish_file "$staging/primary" "$primary" && return
		elif publish_file "$staging/companion" "$companion"; then
			publish_file "$staging/primary" "$primary" && return
			# Without hard links it was moved.
			[ -e "$staging/companion" ] || mv -f "$companion" "$staging/companion"
			rm -f "$companion"
		fi
		[ -e "$primary" ] || [ -e "$companion" ] || return
		sleep 0.1
	done
	return 1
}

# Writes the staged ./layout (+ ./pane_contents/) out as a snapshot, in the
# configured format, and points the session's "last" symlink at it, unless it is
# unchanged. Returns
#   0  "last" names a snapshot with this content
#   1  something failed
#   2  someone else was faster: stage the session again
#   or what the check returned
# The body is a subshell, so the umask can't leak into the caller.
snapshot_create() ( # session, its latest snapshot before it was staged, [check to run last]
	umask 077
	local session="$1" old="$2" check="${3:-true}"
	# Read once, or the file's name and its content could end up in different formats.
	_SNAPSHOT_FORMAT="$(snapshot_format)" || return
	local primary companion file staging="$PERSIST_STAGING"
	local last="$(last_session_file "$session")"
	# An archive is never 0 bytes, so an empty layout has to be caught here. Only
	# save_session can tell a partial one: a migrated layout has no live session.
	\grep -qE "^(pane|grouped_session)${d}" "$staging/layout" 2>/dev/null || return 1
	local hash_file="$(snapshot_hash_file "$session")"
	local new_hash="$(snapshot_content_hash "$staging")"

	# Don't write a duplicate of the latest snapshot. The hash alone can't tell: the
	# file can be damaged, or "last" may have been moved without it.
	local unchanged="false"
	if [ -n "$old" ] && [ "$new_hash" = "$(cat "$hash_file" 2>/dev/null)" ] &&
		[ "$(get_tmux_option "$skip_unchanged_option" "$default_skip_unchanged")" = "on" ]; then
		mkdir "$staging/latest" && snapshot_unpack "$old" "$staging/latest" &&
			[ "$new_hash" = "$(snapshot_content_hash "$staging/latest")" ] && unchanged="true"
	fi

	# Written in the staging area first, so that a failed write (full disk, ...) never
	# leaves a broken snapshot.
	local -a own=()
	if [ "$unchanged" != "true" ]; then
		if [ "$_SNAPSHOT_FORMAT" = "separate" ]; then
			# Without contents too, so that a pair always comes from one save.
			mkdir -p "$staging/pane_contents" &&
				tar czf "$staging/companion" -C "$staging" ./pane_contents &&
				cp "$staging/layout" "$staging/primary"
		else
			local -a content=(./layout)
			[ -d "$staging/pane_contents" ] && content+=(./pane_contents)
			tar czf "$staging/primary" -C "$staging" "${content[@]}"
		fi && publish_staged || return 1
		own=("$primary")
		[ "$_SNAPSHOT_FORMAT" != "separate" ] || own+=("$companion")
	fi

	# The order matters. A restore may be reading the old snapshot, so it must be safe
	# from pruning before "last" moves on. This save can have been held for long, so
	# its own files can be pruned, and the rest may have changed.
	[ -z "$old" ] || snapshot_refresh "$old" || return 1
	for file in "${own[@]}"; do
		changed_within "$file" 10 || return 2
	done
	"$check" || return
	[ "$(readlink "$last")" = "${old##*/}" ] || return 2
	[ "$unchanged" != "true" ] || return 0
	mv -f "$staging/last" "$last" || return 1

	for file in "${own[@]}"; do
		[ -e "$file" ] || { snapshot_last "$session" >/dev/null; return 1; }
	done
	# Record the hash only now: otherwise the next save would be skipped as unchanged.
	# (tmux-resurrect#115, #403)
	printf '%s\n' "$new_hash" > "$hash_file"
	return 0   # without the hash the next save only writes a new snapshot
)

# True if the session's "last" snapshot exists and is non-empty. A dangling
# pointer or a 0-byte (corrupt/interrupted) snapshot is treated as no snapshot,
# so restore skips gracefully instead of failing. (tmux-resurrect#403, #115)
snapshot_valid() {
	local session="$1"
	local last="$(last_session_file "$session")"
	[ -f "$last" ] && [ -s "$last" ]
}

# Unpacks a snapshot (./layout, ./pane_contents/) into the work folder of a restore.
# First into a folder inside it: GNU tar would give the work folder the time and mode in
# an old archive, and a save would remove it as a left-over one.
# The body is a subshell, so the umask can't leak into the caller.
snapshot_extract() ( # snapshot file
	umask 077
	local folder="$PERSIST_STAGING/unpacked"
	mkdir "$folder" && snapshot_unpack "$1" "$folder" && mv "$folder/"* "$PERSIST_STAGING"
)

# path helpers

persist_dir() {
	if [ -z "$_PERSIST_DIR" ]; then
		local path status=0
		path="$(get_tmux_option "$persist_dir_option" "$default_persist_dir")" || status=1
		# expands tilde, $HOME and $HOSTNAME if used in @persist-dir
		echo "$path" | sed "s,\$HOME,$HOME,g; s,\$HOSTNAME,$(hostname),g; s,\~,$HOME,g"
		return "$status"
	else
		echo "$_PERSIST_DIR"
	fi
}
_PERSIST_DIR="$(persist_dir)" && _PERSIST_DIR_READ="true" || _PERSIST_DIR_READ="false"

# tmux session names may contain "/", which is not safe as a bare filename
# component: embedded unescaped, it turns into an unintended directory
# separator under persist_dir and the save silently fails for that session.
# Encode it so the on-disk name always stays a single path segment. "%" is
# escaped first so the encoding stays collision-free: without this, a session
# literally named "a%2Fb" and a session named "a/b" would both sanitize to
# the same string and share a snapshot.
_sanitize_session_for_path() {
	local s="${1//%/%25}"
	printf '%s\n' "${s//\//%2F}"   # echo would take a name like "-n" for an option
}

# Reverses _sanitize_session_for_path, e.g. to recover a real session name
# from a "<sanitized>_last" filename. Order matters: undo "%2F" before "%25"
# (mirrors encoding "%" before "/", so the round trip is exact).
_unsanitize_session_from_path() {
	local s="${1//%2F//}"
	printf '%s\n' "${s//%25/%}"
}

# Name for a new snapshot file now, e.g. "<persist-dir>/cubari_20260619T182833.tgz".
# The session name is the file's prefix so each session is stored separately.
session_file_path() {
	local session="$(_sanitize_session_for_path "$1")"
	echo "$(persist_dir)/${session}_$(date +%Y%m%dT%H%M%S).$(snapshot_extension)"
}

# Symlink pointing at the latest snapshot for a session, e.g.
# "<persist-dir>/cubari_last".
last_session_file() {
	local session="$(_sanitize_session_for_path "$1")"
	echo "$(persist_dir)/${session}_last"
}

pane_contents_dir() {
	echo "${PERSIST_STAGING:-$(persist_dir)/$1}/pane_contents/"
}

pane_contents_file() {
	local save_or_restore="$1"
	# pane_id is "<session>:<window>.<pane>"; window/pane indices are always
	# numeric, so any "/" or "%" in it can only come from the session name -
	# safe to sanitize the whole string the same way session names are.
	local pane_id="$(_sanitize_session_for_path "$2")"
	echo "$(pane_contents_dir "$save_or_restore")/pane-${pane_id}"
}

pane_contents_file_exists() {
	local pane_id="$1"
	[ -f "$(pane_contents_file "restore" "$pane_id")" ]
}

# Erase the stale snapshots of session $1. A snapshot is removed if it is older than
# $2 (@persist-delete-backup-after) days, or if it is beyond the newest $3
# (@persist-max-snapshots, 0 = unlimited). Never the one that "last" names, and no file
# younger than an hour: a save may be about to use it, or a restore may be reading it.
remove_old_backups() {
	local session="$(_sanitize_session_for_path "$1")"
	local delete_after="$2" max_snapshots="$3"
	# Files written by older versions may still be readable by others.
	chmod go-rwx "$(persist_dir)/${session}_"????????T??????{.tgz,.txt,_pane_contents.tgz} \
		"$(persist_dir)/${session}_last.hash" 2>/dev/null
	# After a repair nothing is deleted in the same run.
	[ -e "$(last_session_file "$1")" ] || { snapshot_last "$1" >/dev/null; return; }

	local i=0 snapshot last companion
	local -a stale
	while IFS= read -r snapshot; do
		i=$((i + 1))
		stale=(-mmin +60)
		[ "$max_snapshots" -gt 0 ] 2>/dev/null && [ "$i" -gt "$max_snapshots" ] ||
			stale+=(-mtime "+$delete_after")
		[ -n "$(find "$snapshot" "${stale[@]}" 2>/dev/null)" ] || continue
		# Saves and scripts can change everything at any time. A save refreshes the old
		# snapshot before it moves "last", so "last" is read first and the time again
		# after it, right before the deletion.
		last="$(last_target "$1")" || return
		[ "$snapshot" != "$last" ] || continue
		[ -n "$(find "$snapshot" "${stale[@]}" 2>/dev/null)" ] || continue
		companion="$(snapshot_companion_file "$snapshot")"
		[ ! -e "$companion" ] || [ -n "$(find "$companion" -mmin +60 2>/dev/null)" ] || continue
		rm -f "$snapshot" "$companion"
	done < <(session_snapshots "$1")
}

# Reads the retention settings. Fails if tmux could not be asked: the defaults could
# delete snapshots that the user's own settings keep.
read_retention() {
	_DELETE_AFTER="$(get_tmux_option "$delete_backup_after_option" "$default_delete_backup_after")" &&
		_MAX_SNAPSHOTS="$(get_tmux_option "$max_snapshots_option" "$default_max_snapshots")"
}

# Prints the name of every saved session, also if it starts with a dot. The file names are
# sanitized, and every other function expects the real name.
all_saved_session_names() {
	shopt -s nullglob
	local link
	for link in "$(persist_dir)/"{,.}*_last; do
		link="$(basename "$link")"
		_unsanitize_session_from_path "${link%_last}"
	done
}

file_time() { # file...
	stat -L -c %Y "$@" 2>/dev/null || stat -L -f %m "$@" 2>/dev/null
}

# Prints the age limit for "all" and for automatic restores: a latest snapshot with an
# older file time is too old. It is kept in tmux and stays the same until the server
# ends, because the next save would move it. Prints nothing without any snapshot.
restore_cutoff() {
	local cutoff days session link newest=""
	local -a links=()
	cutoff="$(tmux show-option -gqv "$restore_cutoff_option")"
	if [ -z "$cutoff" ]; then
		while IFS= read -r session; do
			link="$(last_session_file "$session")"
			[ ! -e "$link" ] || links+=("$link")
		done < <(all_saved_session_names)
		[ "${#links[@]}" -eq 0 ] || newest="$(file_time "${links[@]}" | sort -n | tail -1)"
		[ -n "$newest" ] || return
		days="$(get_tmux_option "$delete_backup_after_option" "$default_delete_backup_after")"
		[[ "$days" =~ ^[0-9]+$ ]] || days="$default_delete_backup_after"
		# One day more, as in "find -mtime +7", which pruning uses.
		cutoff=$((newest - (10#$days + 1) * 86400))
		# Another restore can have set it meanwhile, which then counts.
		on_server if-shell -F "#{?$restore_cutoff_option,,1}" "set-option -g $restore_cutoff_option '$cutoff'"
		cutoff="$(tmux show-option -gqv "$restore_cutoff_option")"
	fi
	echo "$cutoff"
}

# Runs remove_old_backups for every saved session (one "<session>_last" each),
# except for the sessions given as arguments. Needs read_retention first.
prune_all_old_backups() {
	local session kept
	while IFS= read -r session; do
		for kept in "$@"; do
			[ "$kept" = "$session" ] && continue 2
		done
		remove_old_backups "$session" "$_DELETE_AFTER" "$_MAX_SNAPSHOTS"
	done < <(all_saved_session_names)
}

# One-time migration of a tmux-resurrect global snapshot (a single
# "tmux_resurrect_<ts>.txt" plus a shared "pane_contents.tar.gz") into per-session
# tmux-persist snapshots. Idempotent via a marker file; never clobbers a session
# that already has a tmux-persist snapshot.
# The body is a subshell, so the umask can't leak into the caller.
migrate_legacy_snapshots() (
	umask 077
	local dir="$(persist_dir)"
	local flag="$dir/.migrated_from_resurrect"
	[ -f "$flag" ] && return

	# Newest old global snapshot: the "last" symlink, else the latest by name.
	shopt -s nullglob
	local old_file="" f
	if [ -e "$dir/last" ]; then
		old_file="$dir/last"
	else
		for f in "$dir/tmux_resurrect_"*.txt; do old_file="$f"; done
	fi
	[ -n "$old_file" ] && [ -e "$old_file" ] || return

	# Unpack the shared pane-contents archive once (old name scheme: pane-<id>). In a
	# folder of its own, because another plugin load can migrate at the same time.
	local work
	work="$(mktemp -d "$dir/.save.XXXXXX")" || return
	local PERSIST_STAGING="$work/staging"
	[ -f "$dir/pane_contents.tar.gz" ] &&
		tar xzmf "$dir/pane_contents.tar.gz" -C "$work" 2>/dev/null

	local sessions session pc
	sessions="$(awk -F'\t' '($1=="pane"||$1=="window"){print $2}' "$old_file" 2>/dev/null | sort -u)"
	while IFS= read -r session; do
		[ -n "$session" ] || continue
		[ -e "$(last_session_file "$session")" ] && continue   # keep existing persist snapshot

		rm -rf "$PERSIST_STAGING"; mkdir "$PERSIST_STAGING"
		session="$session" awk -F'\t' \
			'($1=="pane"||$1=="window"||$1=="grouped_session") && $2==ENVIRON["session"]' \
			"$old_file" > "$PERSIST_STAGING/layout"
		# $session is intentionally left raw (unsanitized) here: this glob
		# matches files extracted from the *old* tmux-resurrect archive, which
		# itself embedded the raw session name unsanitized. If $session
		# contains "/", those legacy files were already misplaced by that
		# older bug at capture time (nested instead of flat) - sanitizing the
		# glob on this side wouldn't find them. nullglob (set above) means
		# this just skips migrating pane contents for that session rather
		# than erroring; the layout itself still migrates via the awk step.
		for pc in "$work/pane_contents/pane-${session}:"*; do
			mkdir -p "$PERSIST_STAGING/pane_contents"
			cp "$pc" "$PERSIST_STAGING/pane_contents/"
		done
		snapshot_create "$session" ""
	done <<EOF
$sessions
EOF

	rm -rf "$work"
	touch "$flag"
)

execute_hook() {
	local kind="$1"
	shift
	local args="" hook=""

	hook=$(get_tmux_option "$hook_prefix$kind" "")

	# If there are any args, pass them to the hook (in a way that preserves/copes
	# with spaces and unusual characters.
	if [ "$#" -gt 0 ]; then
		printf -v args "%q " "$@"
	fi

	if [ -n "$hook" ]; then
		eval "$hook $args"
	fi
}
