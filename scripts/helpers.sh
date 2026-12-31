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

SUPPORTED_VERSION="1.9"
_PERSIST_DIR=""

d=$'\t'

# helper functions
get_tmux_option() {
	local option="$1"
	local default_value="$2"
	local option_value="$(tmux show-option -gqv "$option")"
	if [ -z "$option_value" ]; then
		# Backward compatibility: honor the old tmux-resurrect option name
		# (e.g. @resurrect-dir) when its @persist- equivalent is unset.
		case "$option" in
			@persist-*) option_value="$(tmux show-option -gqv "@resurrect-${option#@persist-}")" ;;
		esac
	fi
	if [ -z "$option_value" ]; then
		echo "$default_value"
	else
		echo "$option_value"
	fi
}

# Ensures a message is displayed for 5 seconds in tmux prompt.
# Does not override the 'display-time' tmux option. Returns whether the
# message actually landed in tmux's own message log, so a caller can tell if
# it had a client to show up in - `-t` picks WHICH session/client context to
# use, it does not manufacture a client: with zero clients attached anywhere
# on the server (a real, common state for a headless auto-save),
# display-message can fail ("no current client") without ever logging
# anything. This can't be detected from its exit status alone - confirmed
# empirically that it can print that error to stderr and still exit 0 - so
# the log is checked directly instead.
# $2 (display_duration) and $3 (target session) are both optional.
# The message is shown literally, so it may contain session names: tmux would
# otherwise run a "#(cmd)" in it.
display_message() {
	local message="${1//\#/##}"
	message="${message//%/%%}"
	local display_duration="${2:-5000}"
	local target="$3"

	# saves user-set 'display-time' option
	local saved_display_time=$(get_tmux_option "display-time" "750")

	# sets message display time to 5 seconds
	tmux set-option -gq display-time "$display_duration"

	# displays message - explicitly targeted at $target when given, instead of
	# relying on tmux's ambient "current client" resolution, which is
	# ambiguous when more than one client is attached
	if [ -n "$target" ]; then
		tmux display-message -t "$target" "$message" 2>/dev/null
	else
		tmux display-message "$message" 2>/dev/null
	fi

	# restores original 'display-time' value
	tmux set-option -gq display-time "$saved_display_time"

	# Only up to the first "#" or "%": tmux may log these differently.
	tmux show-messages 2>/dev/null | \grep -qF -- "${1%%[#%]*}"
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

# True when the name of the session that target $1 resolves to contains a newline
# or a tab. tmux up to 3.1 allows them, and they would read as extra lines and
# fields in a layout file. Asks tmux instead of trusting $1, which may be only one
# line of such a name. A name without newlines yields one line here, however many
# panes and windows the session has; "|" keeps a newline at the end of the name.
session_name_has_newline_or_tab() {
	local target="$1" command names
	[[ "$target" == *[$'\n\t']* ]] && return 0
	for command in "list-panes -s" "list-windows"; do
		names="$(tmux $command -t "$target:" -F "#{session_id} #{session_name}|" 2>/dev/null)"
		# Nothing listed, so no name to judge (":" in a name does this).
		# A later listing can still find a session: save_session checks twice.
		[ -n "$names" ] || continue
		# LC_ALL=C: names may hold invalid UTF-8, which makes BSD sort fail. If it
		# fails anyway, assume the worst.
		names="$(printf '%s\n' "$names" | LC_ALL=C sort -u)"
		[[ -z "$names" || "$names" == *[$'\n\t']* ]] && return 0
	done
	return 1
}

# pane content file helpers

# A snapshot stores a session's layout and (optionally) its pane contents. Two
# on-disk formats share one interface, selected by @persist-snapshot-format:
#   together  - one file: "<session>_<timestamp>.tgz" holding ./layout and
#               ./pane_contents/
#   separate  - "<session>_<timestamp>.txt" (layout) plus a companion
#               "<session>_<timestamp>_pane_contents.tgz" (pane contents)
# Saving/staging always happens under "<persist-dir>/{save,restore}/" as a
# ./layout file and a ./pane_contents/ dir; only snapshot_create/snapshot_extract
# know the format. Restore detects the format from the files, so a snapshot saved
# either way always restores.

snapshot_format() {
	get_tmux_option "$snapshot_format_option" "$default_snapshot_format"
}

# File extension of the primary snapshot file for a new save.
snapshot_extension() {
	if [ "$(snapshot_format)" = "separate" ]; then echo "txt"; else echo "tgz"; fi
}

snapshot_layout_file() {
	# $1 = save | restore
	echo "$(persist_dir)/$1/layout"
}

# Companion pane-contents file for a separate-format snapshot, derived from the
# primary file path: "<...>_<ts>.txt" -> "<...>_<ts>_pane_contents.tgz".
snapshot_companion_file() {
	echo "${1%.*}_pane_contents.tgz"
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

# Writes the staged ./layout (+ ./pane_contents/) out as a snapshot, in the
# configured format, and points the session's "last" symlink at it. Fails if the
# session has no new or unchanged snapshot afterwards.
# The body is a subshell, so the umask can't leak into the caller.
snapshot_create() (
	umask 077
	local session="$1"
	local primary="$(session_file_path "$session")"
	local staging="$(persist_dir)/save"
	# An archive is never 0 bytes, so an empty layout has to be caught here. Only
	# save_session can tell a partial one: a migrated layout has no live session.
	\grep -qE "^(pane|grouped_session)${d}" "$staging/layout" 2>/dev/null || return
	local hash_file="$(snapshot_hash_file "$session")"
	local new_hash="$(snapshot_content_hash "$staging")"

	# Skip writing a duplicate snapshot when content matches the latest one.
	# Refresh the existing snapshot's mtime so age-based pruning keeps it alive,
	# and leave the "last" pointer untouched.
	if [ "$(get_tmux_option "$skip_unchanged_option" "$default_skip_unchanged")" = "on" ]; then
		local last="$(last_session_file "$session")"
		if [ -e "$last" ] && [ "$new_hash" = "$(cat "$hash_file" 2>/dev/null)" ]; then
			local target="$(readlink "$last")"
			touch -h "$last" 2>/dev/null
			touch "$(persist_dir)/$target" 2>/dev/null
			local companion="$(persist_dir)/$(snapshot_companion_file "$target")"
			[ -f "$companion" ] && touch "$companion"
			return 0
		fi
	fi

	if [ "$(snapshot_format)" = "separate" ]; then
		cp "$staging/layout" "$primary"
		if [ -n "$(find "$staging/pane_contents" -type f -print 2>/dev/null | head -1)" ]; then
			tar czf "$(snapshot_companion_file "$primary")" -C "$staging" ./pane_contents
		fi
	else
		tar czf "$primary" -C "$staging" .
	fi
	# Only repoint "last" at a non-empty snapshot, and only then record its
	# hash. A 0-byte primary means the save was interrupted/failed (e.g. the
	# tmux socket vanished mid-save); the previous good pointer must survive
	# instead of being clobbered with a file that makes restore fail - and, on
	# auto-restore, can make tmux exit immediately. Skipping the hash write too
	# means the next save retries for real instead of skip_unchanged matching
	# a hash that was never actually persisted. (tmux-resurrect#115, #403)
	if [ -s "$primary" ]; then
		ln -fs "$(basename "$primary")" "$(last_session_file "$session")"
		printf '%s\n' "$new_hash" > "$hash_file"
	else
		rm -f "$primary"
		# "separate" format may have already written a companion pane-contents
		# archive for this same (now-discarded) primary before we got here -
		# nothing else ever removes it (remove_old_backups()'s pruning glob only
		# matches a companion alongside a surviving primary of the same
		# timestamp), so it would otherwise leak on disk forever.
		rm -f "$(snapshot_companion_file "$primary")"
		return 1
	fi
)

# True if the session's "last" snapshot exists and is non-empty. A dangling
# pointer or a 0-byte (corrupt/interrupted) snapshot is treated as no snapshot,
# so restore skips gracefully instead of failing. (tmux-resurrect#403, #115)
snapshot_valid() {
	local session="$1"
	local last="$(last_session_file "$session")"
	[ -f "$last" ] && [ -s "$last" ]
}

# Populates the restore staging area (./layout, ./pane_contents/) from a
# session's latest snapshot, auto-detecting the on-disk format.
# The body is a subshell, so the umask can't leak into the caller.
snapshot_extract() (
	umask 077
	local session="$1"
	local last="$(last_session_file "$session")"
	rm -rf "$(persist_dir)/restore"
	[ -e "$last" ] || return
	mkdir -p "$(persist_dir)/restore"
	local target="$(readlink "$last")"
	case "$target" in
		*.tgz)
			# together: one tarball with ./layout and ./pane_contents/
			tar xzf "$last" -C "$(persist_dir)/restore" 2>/dev/null
			;;
		*)
			# separate (or a plain layout file): copy the layout, then unpack the
			# companion pane-contents archive if present.
			cp "$last" "$(persist_dir)/restore/layout"
			local companion="$(persist_dir)/$(snapshot_companion_file "$target")"
			[ -f "$companion" ] && tar xzf "$companion" -C "$(persist_dir)/restore" 2>/dev/null
			;;
	esac
	# As root, tar restores the archived mode of "." instead of using the umask.
	chmod 0700 "$(persist_dir)/restore"
)

# path helpers

persist_dir() {
	if [ -z "$_PERSIST_DIR" ]; then
		local path="$(get_tmux_option "$persist_dir_option" "$default_persist_dir")"
		# expands tilde, $HOME and $HOSTNAME if used in @persist-dir
		echo "$path" | sed "s,\$HOME,$HOME,g; s,\$HOSTNAME,$(hostname),g; s,\~,$HOME,g"
	else
		echo "$_PERSIST_DIR"
	fi
}
_PERSIST_DIR="$(persist_dir)"

# A single timestamp shared by every session saved in one save run.
_PERSIST_TIMESTAMP="$(date +"%Y%m%dT%H%M%S")"

# tmux session names may contain "/", which is not safe as a bare filename
# component: embedded unescaped, it turns into an unintended directory
# separator under persist_dir and the save silently fails for that session.
# Encode it so the on-disk name always stays a single path segment. "%" is
# escaped first so the encoding stays collision-free: without this, a session
# literally named "a%2Fb" and a session named "a/b" would both sanitize to
# the same string and share a snapshot.
_sanitize_session_for_path() {
	local s="${1//%/%25}"
	echo "${s//\//%2F}"
}

# Reverses _sanitize_session_for_path, e.g. to recover a real session name
# from a "<sanitized>_last" filename. Order matters: undo "%2F" before "%25"
# (mirrors encoding "%" before "/", so the round trip is exact).
_unsanitize_session_from_path() {
	local s="${1//%2F//}"
	echo "${s//%25/%}"
}

# Per-session snapshot file, e.g. "<persist-dir>/cubari_20260619T182833.tgz".
# The session name is the file's prefix so each session is stored separately.
session_file_path() {
	local session="$(_sanitize_session_for_path "$1")"
	echo "$(persist_dir)/${session}_${_PERSIST_TIMESTAMP}.$(snapshot_extension)"
}

# Symlink pointing at the latest snapshot for a session, e.g.
# "<persist-dir>/cubari_last".
last_session_file() {
	local session="$(_sanitize_session_for_path "$1")"
	echo "$(persist_dir)/${session}_last"
}

pane_contents_dir() {
	echo "$(persist_dir)/$1/pane_contents/"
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

# Erase a session's stale snapshots. A snapshot is removed if it is older than
# @persist-delete-backup-after days, or if it is beyond the newest
# @persist-max-snapshots (0 = unlimited). The timestamp glob is shaped exactly
# (????????T??????) so a session named "a" is never confused with "a_b". If
# every snapshot is removed the "last" symlink ends up dangling, meaning the
# whole session is stale - so its pointer is dropped too.
remove_old_backups() {
	# $1 is a raw (unsanitized) session name, matching session_file_path() and
	# last_session_file() - sanitize once, here, rather than at each use below.
	local session="$(_sanitize_session_for_path "$1")"
	local delete_after="$(get_tmux_option "$delete_backup_after_option" "$default_delete_backup_after")"
	local max_snapshots="$(get_tmux_option "$max_snapshots_option" "$default_max_snapshots")"
	# Without a server the options above read as their defaults, which may delete
	# snapshots that the user's own settings keep.
	tmux show-options -g >/dev/null 2>&1 || return
	shopt -s nullglob
	# Primary snapshot files only ("<session>_<ts>.<ext>"); the exact timestamp
	# glob excludes the "_pane_contents.tgz" companions and never matches "a_b".
	local -a snapshots=( "$(persist_dir)/${session}_"????????T??????"."* )
	# Files written by older versions may still be readable by others.
	chmod go-rwx "$(persist_dir)/${session}_"????????T??????* \
		"$(persist_dir)/${session}_last.hash" 2>/dev/null
	# Sort newest first. The filenames share a prefix and end in a sortable
	# timestamp, so a plain reverse string sort is chronological.
	if [ "${#snapshots[@]}" -gt 1 ]; then
		local oldifs="$IFS"; IFS=$'\n'
		snapshots=( $(printf '%s\n' "${snapshots[@]}" | sort -r) )
		IFS="$oldifs"
	fi
	local i=0 snapshot delete
	for snapshot in "${snapshots[@]}"; do
		delete="false"
		# too old?
		[ -n "$(find "$snapshot" -mtime "+${delete_after}" -print 2>/dev/null)" ] && delete="true"
		# beyond the cap? (index 0 is the newest, so the latest is always kept)
		if [ "$max_snapshots" -gt 0 ] 2>/dev/null && [ "$i" -ge "$max_snapshots" ]; then
			delete="true"
		fi
		if [ "$delete" = "true" ]; then
			# remove the primary and its pane-contents companion (if any)
			rm -f "$snapshot" "$(snapshot_companion_file "$snapshot")"
		fi
		i=$((i + 1))
	done
	# $session is already sanitized above; build the path directly instead of
	# going through last_session_file()/snapshot_hash_file(), which would
	# sanitize a second time and produce the wrong (double-encoded) path.
	local last_link="$(persist_dir)/${session}_last"
	if [ -L "$last_link" ] && [ ! -e "$last_link" ]; then
		rm -f "$last_link" "${last_link}.hash"
	fi
}

# Runs remove_old_backups for every saved session (one "<session>_last" each).
prune_all_old_backups() {
	shopt -s nullglob
	local link session
	for link in "$(persist_dir)/"*_last; do
		session="$(basename "$link")"
		session="${session%_last}"
		# The filename is already sanitized; recover the real session name so
		# remove_old_backups() (which sanitizes its raw-name argument itself)
		# doesn't double-encode it.
		remove_old_backups "$(_unsanitize_session_from_path "$session")"
	done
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

	# Unpack the shared pane-contents archive once (old name scheme: pane-<id>).
	local work="$dir/.migrate"
	rm -rf "$work"; mkdir -p "$work"
	[ -f "$dir/pane_contents.tar.gz" ] &&
		gzip -d < "$dir/pane_contents.tar.gz" | tar xf - -C "$work" 2>/dev/null

	local sessions session pc
	sessions="$(awk -F'\t' '($1=="pane"||$1=="window"){print $2}' "$old_file" 2>/dev/null | sort -u)"
	while IFS= read -r session; do
		[ -n "$session" ] || continue
		[ -e "$(last_session_file "$session")" ] && continue   # keep existing persist snapshot

		rm -rf "$dir/save"; mkdir -p "$dir/save"
		awk -F'\t' -v s="$session" \
			'($1=="pane"||$1=="window"||$1=="grouped_session") && $2==s' \
			"$old_file" > "$dir/save/layout"
		# $session is intentionally left raw (unsanitized) here: this glob
		# matches files extracted from the *old* tmux-resurrect archive, which
		# itself embedded the raw session name unsanitized. If $session
		# contains "/", those legacy files were already misplaced by that
		# older bug at capture time (nested instead of flat) - sanitizing the
		# glob on this side wouldn't find them. nullglob (set above) means
		# this just skips migrating pane contents for that session rather
		# than erroring; the layout itself still migrates via the awk step.
		for pc in "$work/pane_contents/pane-${session}:"*; do
			mkdir -p "$dir/save/pane_contents"
			cp "$pc" "$dir/save/pane_contents/"
		done
		snapshot_create "$session"
	done <<EOF
$sessions
EOF

	rm -rf "$work" "$dir/save"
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
