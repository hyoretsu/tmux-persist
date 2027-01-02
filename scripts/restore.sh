#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/target_helpers.sh"
source "$CURRENT_DIR/variables.sh"
source "$CURRENT_DIR/helpers.sh"
source "$CURRENT_DIR/process_restore_helpers.sh"
source "$CURRENT_DIR/spinner_helpers.sh"
source "$CURRENT_DIR/state_helpers.sh"

# A hook of a save can start a restore. That work folder is not this one's.
unset PERSIST_STAGING

# delimiters: in lists, and between the fields of a prepared layout. "read" drops empty
# fields between tabs.
d=$'\t'
f=$'\037'

# Arguments (any order):
#   quiet      - show no message (used by the auto-restore hook, which fires for every
#                new session). What went wrong is still written to stderr.
#   all        - restore every saved session, not just one (used e.g. by a
#                scheduled/boot-time restore with no "current session" to
#                target - see restore_all_sessions)
#   <session>  - restore this session instead of the current one
#   -- <session> - the same, whatever the name says (it may be "all" or "quiet")
#   _deferred_focus_restore - internal, not user-facing: the call of a client-attached
#              hook that older versions set. Only removes that hook.
#   _session_id=<id> - internal, not user-facing: restore the live session with
#              this tmux id, whatever its name (it may be "all" or "quiet").
#              Does nothing if that session is already gone, or if it has a state.
#   _server_pid=<pid> - internal, not user-facing: do nothing on any other server.
#   _hook      - internal, not user-facing: the call comes from the plugin's own
#              session-created hook.
# Each session is saved separately (files named "<session>_*"), so restore only
# ever touches this one session, and the original of its group. Without "all" or a
# session argument the session the client is attached to is restored.
RESTORE_SESSION=""
RESTORE_SESSION_ID=""   # empty if the session is not live
RESTORE_ORIGIN=""       # "hook" or empty
RESTORE_QUIET="false"
RESTORE_ALL="false"
RESTORE_AUTOMATIC="false"   # by the hook, or while the plugin is loaded
RESTORE_STARTUP="false"     # with "all": by @persist-startup-restore
RESTORE_DEFERRED_FOCUS="false"
NAME_REQUIRED="false"   # after "--", an empty name does not mean the current session
# Before any session is looked up: on another server, its id is another session's.
SERVER_PID="$(tmux display-message -p "#{pid}" 2>/dev/null)"
while [ "$#" -gt 0 ]; do
	case "$1" in
		quiet) RESTORE_QUIET="true" ;;
		all) RESTORE_ALL="true" ;;
		_deferred_focus_restore) RESTORE_DEFERRED_FOCUS="true" ;;
		_session_id=*)
			RESTORE_SESSION_ID="${1#*=}"
			RESTORE_SESSION="$(session_name_by_id "$RESTORE_SESSION_ID")" || exit 0
			RESTORE_AUTOMATIC="true"
			;;
		_server_pid=*) [ "$SERVER_PID" = "${1#*=}" ] || exit 0; RESTORE_STARTUP="true" ;;
		_hook) RESTORE_ORIGIN="hook" ;;
		--) NAME_REQUIRED="true"; RESTORE_SESSION="$2"; RESTORE_SESSION_ID=""; shift ;;
		*) RESTORE_SESSION="$1"; RESTORE_SESSION_ID="" ;;
	esac
	shift
done
if [ "$RESTORE_ALL" != "true" ] && [ "$RESTORE_DEFERRED_FOCUS" != "true" ]; then
	if [ -z "$RESTORE_SESSION" ] && [ "$NAME_REQUIRED" = "true" ]; then
		[ "$RESTORE_QUIET" = "true" ] || display_message "tmux-persist: no session named "
		exit 0
	fi
	[ -n "$RESTORE_SESSION" ] || RESTORE_SESSION="$(tmux display-message -p "#{client_session}")"
	[ -n "$RESTORE_SESSION_ID" ] || RESTORE_SESSION_ID="$(session_id_by_name "$RESTORE_SESSION")"
fi

# The results, one per line, for the message and for stderr.
REPORT=""
KEPT="false"          # whether a shell was kept in the place of a saved program
ANY_SAVED="false"     # whether there was any snapshot
HANDLED="$d"          # the sessions that were looked at
RETRY_BUDGET_MS=""

# About the session that is being restored. See restore_session.
TARGET=""             # "<id>:", empty as long as the session is not live
STATE=""              # what it was before this restore
OWN_STATE=""          # what it is during it
INTERRUPTED=""        # "true" if an earlier restore of it stopped halfway
CREATED_SESSION=""    # "true" if this restore created it
OLD_PANE=""           # its only pane, which a restored one may replace
OLD_PANE_SHELL=""     # what ran in it when it was checked
REPLACED=""           # "true" once that is done
EXISTING=""           # the panes and windows that were there before, see pane_at
CREATED_PANES=""      # the panes that this restore created, newest first
OWN_WINDOWS=""        # the windows that it created, as "<tab>0 @5", by their saved numbers
MISSING=0             # number of saved panes that are not there
WAITED_MS=0           # see wait_to_retry
LOST=""               # why this restore must leave the session alone from now on
IDLE=""               # saved programs whose place has only a shell from before
REFUSED=""            # saved programs that can't be typed safely
NOT_TYPED=""          # saved programs whose new pane showed no waiting shell
TOO_LONG=""           # saved programs that are too long for the shell in their new pane
TEXT_LOST=""          # "true" if a pane was created without its saved text
SAVED_NAME=""         # its name in the snapshot
LAYOUT=""             # file with the prepared layout, see load_snapshot

reset_session() {
	STATE="" OWN_STATE="" INTERRUPTED="" CREATED_SESSION="" OLD_PANE="" REPLACED=""
	EXISTING="" CREATED_PANES="" OWN_WINDOWS="" MISSING=0 WAITED_MS=0
	LOST="" IDLE="" REFUSED="" NOT_TYPED="" TOO_LONG="" TEXT_LOST=""
}

show_output() {
	[ "$RESTORE_QUIET" != "true" ]
}

# A command in it can have control characters.
report() { # text
	REPORT+="${REPORT:+$'\n'}$(printf '%s' "$1" | LC_ALL=C tr '\001-\037\177' '?')"
}

# A hook that exits must not stop the restore halfway.
run_hook() {
	( execute_hook "$1" ) < /dev/null
}

# --- the snapshot ---

# Unpacks a snapshot into a work folder of this restore's own, and prepares its layout:
# one line per pane, window or group, without the session's name.
#
# A window or pane number becomes part of a tmux target, where "0;" would start another
# command, so lines with anything but a number are dropped, and so are lines without a
# session name. (tmux-resurrect#415)
# tmux-resurrect before 2021-08 saved the window name with each pane, and no pane title.
# tmux 1.9 wrote a space for a window without flags.
# Returns 2 if the snapshot is good, but there was no space to unpack it.
load_snapshot() { # snapshot file
	if ! { staging_create restore && snapshot_extract "$1"; }; then
		snapshot_readable "$1" && return 2
		return 1
	fi
	LAYOUT="$PERSIST_STAGING/prepared"
	SAVED_NAME="$(LC_ALL=C awk -F'\t' '/^(pane|grouped_session)\t/ && $2 != "" { print $2; exit }' "$PERSIST_STAGING/layout")"
	( umask 077; name="$SAVED_NAME" LC_ALL=C awk -F'\t' -v OFS='\037' '
		function text(s) { gsub(/\037/, "?", s); return s }
		$2 "" != ENVIRON["name"] "" || $2 == "" { next }
		$1 != "grouped_session" && $3 !~ /^[0-9]+$/ { next }
		$1 == "pane" {
			flags = $5; number = $6; title = $7; directory = $8; command = $11
			if ($6 ~ /^:[-*#!~+MZ ]*$/ && $7 ~ /^[0-9]+$/) { names[$3] = $4; flags = $6; number = $7; title = "" }
			if (number !~ /^[0-9]+$/) next
			sub(/^:/, "", directory)
			sub(/^:/, "", command)
			for (i = 12; i <= NF; i++) command = command "\t" $i
			print "pane", $3 + 0, number + 0, $9, (flags ~ /Z/), text(title), text(directory), command
		}
		$1 == "window" {
			if ($4 !~ /^:/) { automatic = ":"; layout = $6; flags = $5; active = $4; name = names[$3] }
			else { automatic = $8; layout = $7; flags = $6; active = $5; name = $4 }
			sub(/^:/, "", name)
			print "window", $3 + 0, active, (flags ~ /-/), layout, automatic, text(name)
		}
		$1 == "grouped_session" && $4 ~ /^:[0-9]*$/ && $5 ~ /^:[0-9]*$/ { print "group", substr($4, 2), substr($5, 2), $3 }
	' "$PERSIST_STAGING/layout" > "$LAYOUT" ) || return 2
	[ -s "$LAYOUT" ]
}

layout_lines() { # pane|window|group
	LC_ALL=C \grep "^$1$f" "$LAYOUT"
}

# Leaves the texts that a slow shell has not read yet. Their folder goes with a later save.
remove_work_folder() {
	[ -n "$PERSIST_STAGING" ] || return
	rm -r "$PERSIST_STAGING"/{layout,prepared,pane_contents,unpacked} 2>/dev/null
	rmdir "$PERSIST_STAGING/shown" "$PERSIST_STAGING" 2>/dev/null
	unset PERSIST_STAGING
}

is_too_old() { # snapshot file
	local cutoff time
	cutoff="$(restore_cutoff)"
	time="$(file_time "$1")"
	[ -n "$cutoff" ] && [ -n "$time" ] && [ "$time" -lt "$cutoff" ]
}

# --- the state, see state_helpers.sh ---

# Reads the state. Fails if this restore must leave the session alone.
read_state() {
	STATE="$(session_state "$TARGET")" || { report "'$RESTORE_SESSION' skipped: it was closed"; return 1; }
	[ "$RESTORE_AUTOMATIC" != "true" ] || [ -z "$STATE" ] || return
	case "$STATE" in
		restoring-*)
			restore_owner_alive "$STATE" && { report_owned; return 1; }
			INTERRUPTED="true" ;;
		unfinished) INTERRUPTED="true" ;;
	esac
	return 0
}

report_owned() {
	[ "$RESTORE_AUTOMATIC" = "true" ] || report "'$RESTORE_SESSION' skipped: it is already being restored"
}

new_own_state() {
	OWN_STATE="restoring-$$-$(date +%s)"
}

claim_session() {
	new_own_state
	session_state_set "$TARGET" "$STATE" "$OWN_STATE" && return
	local state
	if ! state="$(session_state "$TARGET")"; then
		report "'$RESTORE_SESSION' skipped: it was closed"
	elif [ "$state" = "$STATE" ]; then
		# Someone set the option by hand, for this session or globally.
		report "'$RESTORE_SESSION' skipped: its option @persist-session can't be changed. Unset it, also the global one"
	else
		report_owned
	fi
	return 1
}

report_not_loaded() { # session with the snapshot, status of load_snapshot
	if [ "$2" -eq 2 ]; then
		# Automatic saves must not replace the snapshot.
		case "$STATE" in
			done*) ;;
			*) [ -z "$TARGET" ] || session_state_set "$TARGET" "$STATE" "unfinished" ;;
		esac
		report "'$1' was not restored: its latest snapshot could not be unpacked. Is the disk full?"
	else
		release_untouched
		report "'$1' was not restored: its latest snapshot is damaged. Older snapshots of it may exist"
	fi
}

# Nothing was restored, so nothing is pending.
release_untouched() {
	case "$STATE" in
		done*) ;;
		*) [ -z "$TARGET" ] || session_state_set "$TARGET" "$STATE" "done" ;;
	esac
}

# Checked before each change: the session can be closed, and if this restore is taken for
# dead, the next one takes the session over.
owns_session() {
	local state
	[ -z "$LOST" ] || return
	if ! state="$(session_state "$TARGET")"; then
		LOST="it was closed"
	elif [ "$state" != "$OWN_STATE" ]; then
		LOST="another restore took it over"
	fi
	[ -z "$LOST" ]
}

# --- the pane that may be replaced ---

only_pane() {
	local panes="$(tmux list-panes -s -t "$TARGET" -F "#{pane_id}" 2>/dev/null)"
	[[ "$panes" == *$'\n'* ]] || echo "$panes"
}

# True if the pane was started without a command of its own. tmux prints the command in
# quotes.
started_as_plain_shell() { # start-command default-command
	local command="$1"
	[ -z "$command" ] || [ "$command" = "$2" ] && return
	command="${command#[\"\']}"
	command="${command%[\"\']}"
	[ "$(printf '%s\n' "$command" | LC_ALL=C sed 's/\\\(.\)/\1/g')" = "$2" ]
}

# True if the old pane may be replaced: the session is new, the pane is its only one and
# nobody else's, no restore created it, and it shows an unused shell. Whatever can't be
# checked counts as use.
# A new pane has no shell for a moment, and a new shell runs programs while it starts, so
# wait up to 3 seconds. The hook doesn't wait for a program that stays in the first 5
# seconds of a session: some prompts keep one.
# Nothing may happen between this and the removal.
may_replace_old_pane() {
	local terminal pid command alone now age id created window mark shell default_shell start_command default_command
	local others panes seen deadline=$((SECONDS + 3))
	[ -n "$OLD_PANE" ] || return
	read -r terminal pid command <<< "$(pane_terminal "$OLD_PANE")"
	while :; do
		runs_nothing_else "$terminal" "$pid" "$command"
		alone=$?
		now="$(date +%s)"
		# Not with display-message: without the pane, #{session_created} ends the server of
		# tmux 3.2a.
		{
			read -r id created window mark
			IFS= read -r shell
			IFS= read -r default_shell
			IFS= read -r start_command
			IFS= read -r default_command
		} <<< "$(tmux list-panes -s -t "$TARGET" -f "#{==:#{pane_id},$OLD_PANE}" -F "#{pane_id} #{session_created} #{window_id} #{@persist-pane}
#{pane_current_command}
#{default-shell}
#{pane_start_command}
#{default-command}" 2>/dev/null)"
		[ "$id" = "$OLD_PANE" ] && [ -z "$mark" ] || return
		OLD_PANE_SHELL="$shell"
		# Not with #{window_linked}: tmux 3.2a also prints 1 while the session's hook runs.
		[ "$(tmux list-windows -a -F "#{window_id}" 2>/dev/null | \grep -cx "$window")" = 1 ] || return
		started_as_plain_shell "$start_command" "$default_command" || return
		age=$((now - created))
		[ "$RESTORE_ORIGIN" = "hook" ] || { [ "$age" -ge 0 ] && [ "$age" -lt 60 ]; } || return
		others="" seen=""
		panes="$(tmux list-panes -s -t "$TARGET" -F "#{pane_id}" 2>/dev/null)"
		for id in $panes; do
			case "$d${CREATED_PANES// /$d}$d" in
				*"$d$id$d"*) ;;
				*) [ "$id" = "$OLD_PANE" ] && [ -z "$seen" ] && seen="true" || others="true" ;;
			esac
		done
		[ -n "$seen" ] && [ -z "$others" ] || return 1
		[ "$RESTORE_ORIGIN" != "hook" ] || [ "$age" -lt 0 ] || [ "$age" -ge 5 ] || [ "$alone" -eq 0 ] || alone=3
		if is_shell "$shell" "$default_shell"; then
			case "$alone" in 0|3) return 0 ;; esac
		fi
		[ "$SECONDS" -lt "$deadline" ] || return 1
		sleep 0.1
	done
}

# Called once the first restored pane exists. Without that one, the session would close.
# The restored windows must keep their numbers, also with renumber-windows. That option is
# off only during the one call that removes the pane.
replace_old_pane() {
	local pane="$OLD_PANE" restored unchanged renumber
	local -a undo=(-u -t "$TARGET" renumber-windows)
	owns_session || return
	renumber="$(tmux show-options -qv -t "$TARGET" renumber-windows 2>/dev/null)"
	[ -z "$renumber" ] || undo=(-t "$TARGET" renumber-windows "$renumber")
	if may_replace_old_pane; then
		restored="#{==:#{session_id}: #{pane_id} #{?pane_dead,1,0},$TARGET $NEW_PANE 0}"
		unchanged="#{&&:#{==:#{pane_id},$pane},#{==:#{pane_current_command},$OLD_PANE_SHELL}}"
		if call_printed killed "$(on_server if-shell -F -t "$NEW_PANE" "$restored" "$(tmux_command if-shell -F -t "$pane" "$unchanged" \
			"$(tmux_command set-option -t "$TARGET" renumber-windows off "$THEN" kill-pane -t "$pane" \
				"$THEN" set-option "${undo[@]}" "$THEN" display-message -p "persist-killed-$$")")" 2>/dev/null)"; then
			REPLACED="true"
			OWN_WINDOWS+="$EXISTING"
		fi
	fi
	OLD_PANE=""
}

# --- panes ---

# Tmux option stored in a global variable so that we don't have to "ask"
# tmux server each time.
cache_tmux_default_command() {
	# A live session may have its own default-shell, and that is the one tmux runs
	# the pane's command with.
	local default_shell=""
	[ -z "$TARGET" ] || default_shell="$(tmux show-options -t "$TARGET" -qv default-shell 2>/dev/null)"
	[ -n "$default_shell" ] || default_shell="$(get_tmux_option "default-shell" "")"
	local opt="$(login_shell_opt "$default_shell")"
	export TMUX_DEFAULT_COMMAND="$(get_tmux_option "default-command" "$opt$default_shell")"
}

tmux_default_command() {
	echo "$TMUX_DEFAULT_COMMAND"
}

# The pane shows its saved text, and removes the file itself: a shell can start long after
# this restore has ended.
pane_creation_command() { # file with the text
	# Fall back to a real shell if tmux has no default command/shell configured.
	# Otherwise the pane would run "cat <file>; exec" with nothing after exec,
	# exit immediately and the pane (and possibly the session) would close.
	local shell_command="$(tmux_default_command)"
	[ -n "$shell_command" ] || shell_command="${SHELL:-/bin/sh}"
	# The path is the user's. Quotes and backslashes are moved out of the single quotes
	# so that any shell, fish included, reads them literally.
	local file="$(printf '%s\n' "$1" | sed "s/['\\\\]/'\\\\&'/g")"
	echo "cat '$file'; rm -f '$file'; exec $shell_command"
}

# Escapes $1 for a tmux argument that is expanded as a format, so that it arrives
# as it is and "#(cmd)" does not run cmd. tmux leaves hashes before a "[" alone.
escape_argument() {
	local LC_ALL=C text="$1" escaped="" hashes regex='^([^#]*)(#+)(.*)$'
	while [[ "$text" =~ $regex ]]; do
		hashes="${BASH_REMATCH[2]}"
		text="${BASH_REMATCH[3]}"
		escaped="$escaped${BASH_REMATCH[1]}$hashes"
		[[ "$text" == "["* ]] || escaped="$escaped$hashes"
	done
	printf '%s\n' "$escaped$text"
}

# Sets a window name or pane title with the given command. Some tmux
# versions put a backslash before some characters when they store it. The saved text
# already has those then, so remove one level if it did not come back as it was.
set_text() { # text target format command...
	local text="$1" target="$2" format="$3"; shift 3
	"$@" "$(escape_argument "$text")"
	[[ "$text" != *\\* ]] || [ "$(tmux display-message -p -t "$target" "$format")" = "$text" ] ||
		"$@" "$(escape_argument "$(printf '%s\n' "$text" | LC_ALL=C sed 's/\\\(.\)/\1/g')")"
}

# Sets MARK to the commands that mark a pane, for the call that creates it. They print which
# pane gets the mark, and what it had: a hook of the user can run before them and move panes.
MARK=()
mark_commands() { # target
	MARK=("$THEN" display-message -p -t "$1" "persist-mark-$$ #{pane_id} #{@persist-pane}"
		"$THEN" set-option -p -t "$1" @persist-pane restored)
}

# Moves the mark to $NEW_PANE if another pane got it.
correct_mark() { # what the call printed
	local marked before
	read -r _ marked before <<< "$(\grep "^persist-mark-$$ " <<< "$1")"
	[ "$marked" != "$NEW_PANE" ] || return
	on_server set-option -p -t "$NEW_PANE" @persist-pane restored
	[ -z "$marked" ] || [ -n "$before" ] || on_server set-option -p -u -t "$marked" @persist-pane
}

# Creates a session with its state and exactly the name $RESTORE_SESSION, and marks its pane.
# That is one call, so the session's hook finds the state. tmux expands a new name as a
# format, so the name is read from an option. Sets TARGET, and NEW_WINDOW (its number and id) and NEW_PANE to
# what is in it. Returns
#   1  tmux could not create it
#   2  another session has the name by now
#   3  this tmux changes the name
#   4  it was closed at once
NEW_PANE=""
NEW_WINDOW=""
create_session() { # new-session argument...
	local name="$RESTORE_SESSION" temporary="persist-restore-$$" option="@persist-name-$$" made id now
	mark_commands "$temporary:"
	[ "$1" != -t ] || MARK=()   # the pane is one of the original
	new_own_state
	made="$(on_server new-session -d -P -F "#{session_id} #{pane_id} #{window_index} #{window_id}" -s "$temporary" "$@" "${MARK[@]}" \
		"$THEN" set-option -t "$temporary:" @persist-session "$OWN_STATE" \
		"$THEN" set-option -t "$temporary:" -- "$option" "$name" \
		"$THEN" rename-session -t "$temporary:" "#{$option}" 2>/dev/null)"
	[ -n "$made" ] || return 1
	read -r id NEW_PANE NEW_WINDOW <<< "$made"
	[ "${#MARK[@]}" -eq 0 ] || correct_mark "$made" 2>/dev/null
	now="$(created_session_name "$id")"
	if [ "$now" != "$name" ] && [[ "$name" == *\\* ]]; then
		# Some versions put a backslash before some characters. The saved name already has
		# those, so remove one level.
		on_server set-option -t "$id:" -- "$option" "$(printf '%s\n' "$name" | LC_ALL=C sed 's/\\\(.\)/\1/g')" \
			"$THEN" rename-session -t "$id:" "#{$option}" 2>/dev/null
		now="$(created_session_name "$id")"
	fi
	[ -n "$now" ] || return 4
	if [ "$now" != "$name" ]; then
		on_server if-shell -F -t "$id:" "#{==:#{@persist-session},$OWN_STATE}" "kill-session -t '$id:'" 2>/dev/null
		session_id_by_name "$name" >/dev/null && return 2
		return 3
	fi
	on_server set-option -u -t "$id:" "$option" 2>/dev/null
	TARGET="$id:"
	CREATED_SESSION="true"
}

# Prints nothing if the session is gone.
created_session_name() { # id
	local names="$(on_server list-windows -t "$1:" -F "#{session_name}" 2>/dev/null)"
	printf '%s\n' "${names%%$'\n'*}"
}

# Creates one saved pane, in the session if it is live, or else with it. The same call marks
# it, so that no later restore replaces it.
create_pane() { # window pane title dir
	local window="$1" place="$1.$2" title="$3" dir="$4" shown="" text_lost="" own found made status
	local -a arguments
	# Old versions saved a space as "\ ".
	[ -d "$dir" ] || dir="${dir//\\ / }"
	dir="${dir/#\~/$HOME}"
	arguments=(-c "$(escape_argument "$dir")")
	if pane_contents_file_exists "$SAVED_NAME:$place"; then
		# A copy, because this pane can be lost and created again.
		if shown="$(mkdir -p -m 0700 "$PERSIST_STAGING/shown" && mktemp "$PERSIST_STAGING/shown/pane-XXXXXX")" &&
			cat "$(pane_contents_file restore "$SAVED_NAME:$place")" > "$shown"; then
			arguments+=("$(pane_creation_command "$shown")")
		else
			[ -z "$shown" ] || rm -f "$shown"
			shown=""
			text_lost="true"
		fi
	fi
	NEW_PANE=""
	if [ -z "$TARGET" ]; then
		create_session "${arguments[@]}"
		status=$?
		if [ "$status" -eq 0 ]; then
			own="${NEW_WINDOW#* }"
			[ "${NEW_WINDOW%% *}" = "$window" ] || on_server move-window -s "$TARGET$own" -t "$TARGET$window"
			OWN_WINDOWS="$d$window $own$OWN_WINDOWS"
		fi
	else
		# In the order of the file, so a pane goes behind the last one of its window. The
		# window is known by its id, because its number can change at any time.
		own="$(pane_at "$window" "$OWN_WINDOWS")"
		found="${own:-$(pane_at "$window" "$EXISTING")}"
		found="$(tmux list-panes -s -t "$TARGET" -F "#{window_id} #{pane_index} #{pane_id}" 2>/dev/null |
			awk -v window="$found" '$1 == window { found = $0 } END { print found }')"
		if [ -n "$found" ]; then
			split_pane $found "${arguments[@]}" || {
				# Make room, but never in a window that was there before.
				[ -n "$own" ] &&
					on_server select-layout -t "$own" tiled >/dev/null 2>&1 &&
					split_pane $found "${arguments[@]}"
			}
		else
			mark_commands "$TARGET$window"
			made="$(on_server new-window -d -P -F "#{pane_id} #{window_id}" -t "$TARGET$window" "${arguments[@]}" "${MARK[@]}" 2>/dev/null)"
			read -r NEW_PANE own <<< "$made"
			[ -z "$NEW_PANE" ] || OWN_WINDOWS="$d$window $own$OWN_WINDOWS"
		fi
		[ -n "$NEW_PANE" ]
		status=$?
		[ "$status" -ne 0 ] || correct_mark "$made" 2>/dev/null
	fi
	if [ "$status" -eq 0 ]; then
		CREATED_PANES="$d$place $NEW_PANE$CREATED_PANES"
		[ -z "$text_lost" ] || TEXT_LOST="true"
		set_text "$title" "$NEW_PANE" "#{pane_title}" on_server select-pane -t "$NEW_PANE" -T 2>/dev/null
	elif [ -n "$shown" ]; then
		rm -f "$shown"
	fi
	return "$status"
}

# Splits the last pane of a window. The new one comes right after it, which gives its number
# for the mark. A zoomed window stays zoomed. tmux checks both itself, as the user can change
# them. Sets "made" of the caller to what the call printed.
split_pane() { # window-id pane-number pane-id split-window-argument...
	local window="$TARGET$1" number="$2" pane="$3"; shift 3
	local -a split=(split-window -d -P -F "#{pane_id}" -t "$pane")
	mark_commands "$window.$((number + 1))"
	made="$(on_server if-shell -F -t "$window.$number" "#{==:#{pane_id},$pane}" \
		"$(tmux_command if-shell -F -t "$pane" "#{window_zoomed_flag}" \
			"$(tmux_command "${split[@]}" -Z "$@" "${MARK[@]}")" \
			"$(tmux_command "${split[@]}" "$@" "${MARK[@]}")")" 2>/dev/null)"
	NEW_PANE="${made%%$'\n'*}"
	[ -n "$NEW_PANE" ]
}

# Prints the prepared lines of the saved panes that are not there.
missing_panes() {
	local type window index rest pane live list
	live="$d$(tmux list-panes -s -t "$TARGET" -F "#{pane_id}" 2>/dev/null | tr '\n' "$d")"
	while IFS="$f" read -r type window index rest; do
		for list in "$EXISTING" "$CREATED_PANES"; do
			pane="$(pane_at "$window.$index" "$list")" && [[ "$live" == *"$d$pane$d"* ]] && continue 2
		done
		printf '%s\n' "$type$f$window$f$index$f$rest"
	done < <(layout_lines pane)
}

# Creates them, and sets MISSING to the number that is still not there.
create_missing_panes() {
	local _ window index title dir
	while IFS="$f" read -r _ window index _ _ title dir _; do
		owns_session || return
		create_pane "$window" "$index" "$title" "$dir" || continue
		[ -z "$OLD_PANE" ] || replace_old_pane
	done < <(missing_panes)
	count_missing_panes
}

count_missing_panes() {
	MISSING="$(missing_panes | \grep -c '')"
}

# A `tmux kill-server` used to recreate a bulk-restore source session returns
# before the server finishes reaping child panes (measured ~33ms/pane), so a
# session can start restoring while its old panes are still mid-teardown on
# the same socket, and silently lose or partially restore it. To guard against
# that, "all" creates missing panes again with exponential backoff, up to a
# give-up budget of twice the teardown time of the whole fleet's saved panes - a
# bigger bulk restore is expected to see more server contention, so it gets more
# time to settle. Each session's retry sequence is independent, so one
# persistently-broken session never shortens the retries of another one.
#
# Waits before the next attempt, or fails if there is none.
wait_to_retry() {
	local backoff_ms=$((WAITED_MS + 200))   # 200, 400, 800, ...
	[ "$RESTORE_ALL" = "true" ] || return
	[ -n "$RETRY_BUDGET_MS" ] || RETRY_BUDGET_MS=$(($(saved_pane_count) * 33 * 2))
	[ "$WAITED_MS" -lt "$RETRY_BUDGET_MS" ] || return
	sleep "$(awk -v ms="$backoff_ms" 'BEGIN { printf "%.3f", ms / 1000 }')"
	WAITED_MS=$((WAITED_MS + backoff_ms))
}

# Number of panes in the latest snapshots of all sessions. Lines without a session name
# never become a pane.
saved_pane_count() {
	local session file
	while IFS= read -r session; do
		file="$(last_target "$session")" || continue
		case "$file" in
			*.tgz) tar xzOf "$file" ./layout 2>/dev/null ;;
			*) cat "$file" ;;
		esac
	done < <(all_saved_session_names) | \grep -c $'^pane\t[^\t]'
}

# --- windows, programs and focus ---

# Only in windows that this restore created.
restore_window_properties() {
	local _ window layout automatic name target
	while IFS="$f" read -r _ window _ _ layout automatic name; do
		target="$(pane_at "$window" "$OWN_WINDOWS")" || continue
		on_server select-layout -t "$target" -- "$layout"
		# `rename-window` is an extra command in some scenarios, but we opted for
		# always doing it to keep the code simple.
		[ -z "$name" ] || set_text "$name" "$target" "#{window_name}" on_server rename-window -t "$target" --
		case "$automatic" in
			on|off) on_server set-option -w -t "$target" automatic-rename "$automatic" ;;
			*) on_server set-option -w -u -t "$target" automatic-rename ;;
		esac
	done < <(layout_lines window) >/dev/null 2>&1
}

# True if the pane shows a shell, and nothing else runs in it as far as that can be told.
# It may still be starting, so wait for it until then.
shows_idle_shell() { # pane deadline
	local terminal pid command shell deadline="$2"
	read -r terminal pid command <<< "$(pane_terminal "$1")"
	while :; do
		runs_nothing_else "$terminal" "$pid" "$command"
		if [ $? -ne 1 ]; then
			shell="$(tmux display-message -p -t "$1" "#{pane_current_command} #{default-shell}" 2>/dev/null)"
			is_shell "${shell%% *}" "${shell#* }" && return
		fi
		[ "$SECONDS" -lt "$deadline" ] || return 1
		sleep 0.1
	done
}

# Types the saved programs into the panes that this restore created. Sets NOT_TYPED to
# those whose pane shows no waiting shell, TOO_LONG to those that its shell can't read, REFUSED to those that can't be typed safely, and
# IDLE to those of other panes that only show a shell.
restore_programs() {
	local _ window index dir command pane i last_try="" deadline=$((SECONDS + 10))
	local -a commands=() long=() windows=() indexes=() dirs=()
	restore_pane_processes_enabled || return
	while IFS="$f" read -r _ window index _ _ _ dir command; do
		[ -n "$command" ] && pane_at "$window.$index" "$CREATED_PANES" >/dev/null || continue
		commands+=("$command") windows+=("$window") indexes+=("$index") dirs+=("$dir")
	done < <(layout_lines pane)
	# A shell can start slowly. The others don't wait for it.
	while [ "${#commands[@]}" -gt 0 ]; do
		[ "$SECONDS" -lt "$deadline" ] || last_try="true"
		for i in "${!commands[@]}"; do
			owns_session || return
			restore_pane_process "${commands[$i]}" "$RESTORE_SESSION" "${windows[$i]}" "${indexes[$i]}" "${dirs[$i]}" "$last_try" 2>/dev/null
			case $? in
				1) long[$i]=""; continue ;;
				4) long[$i]="true"; continue ;;
				2) REFUSED+="${REFUSED:+, }${commands[$i]}" ;;
				5) TOO_LONG+="${TOO_LONG:+, }${commands[$i]}" ;;
			esac
			unset "commands[$i]"
		done
		[ "${#commands[@]}" -gt 0 ] && [ -z "$last_try" ] || break
		sleep 0.1
	done
	for i in "${!commands[@]}"; do
		if [ -n "${long[$i]}" ]; then
			TOO_LONG+="${TOO_LONG:+, }${commands[$i]}"
		else
			NOT_TYPED+="${NOT_TYPED:+, }${commands[$i]}"
		fi
	done

	# After an interruption, a shell may still be starting. All panes share the time.
	deadline="$SECONDS"
	[ -z "$INTERRUPTED" ] || deadline=$((SECONDS + 3))
	while IFS="$f" read -r _ window index _ _ _ dir command; do
		[ -n "$command" ] && ! pane_at "$window.$index" "$CREATED_PANES" >/dev/null &&
			pane="$(pane_at "$window.$index" "$EXISTING")" &&
			process_should_be_restored "$command" && shows_idle_shell "$pane" "$deadline" || continue
		if command_to_type "$command" "$dir" >/dev/null 2>&1; then
			IDLE+="${IDLE:+, }$command"
		else
			REFUSED+="${REFUSED:+, }$command"
		fi
	done < <(layout_lines pane)
}

# The active pane and zoom of windows that this restore created, then the active and the
# last window of a session that it created. No client is moved.
restore_focus() {
	local _ window index active zoomed last pane own window_lines
	while IFS="$f" read -r _ window index active zoomed _; do
		[ "$active" = 1 ] && own="$(pane_at "$window" "$OWN_WINDOWS")" || continue
		pane="$(pane_at "$window.$index" "$CREATED_PANES")" || continue
		owns_session || return
		# The user can have moved the pane, or zoomed it already.
		on_server if-shell -F -t "$pane" "#{==:#{window_id},$own}" "select-pane -t $pane" 2>/dev/null
		[ "$zoomed" != 1 ] ||
			on_server if-shell -F -t "$pane" "#{==:#{window_id} #{window_zoomed_flag},$own 0}" "resize-pane -Z -t $pane" 2>/dev/null
	done < <(layout_lines pane)
	[ -n "$CREATED_SESSION$REPLACED" ] || return
	window_lines="$(layout_lines window)"
	last="$(awk -F "$f" '$4 == 1 { print $2; exit }' <<< "$window_lines")"
	active="$(awk -F "$f" '$3 == 1 { print $2; exit }' <<< "$window_lines")"
	IFS="$f" read -r _ last active _ <<< "$(layout_lines group || echo "$f$last$f$active$f")"
	for window in $last $active; do
		# The member of a group has the windows of the original, with the same numbers.
		own="$(pane_at "$window" "$OWN_WINDOWS")" || { [ -z "$OWN_WINDOWS" ] && own="$window"; } || continue
		on_server select-window -t "$TARGET$own" 2>/dev/null
	done
}

# --- one session ---

# Restores $RESTORE_SESSION, from the snapshot of the session $1 if that is given. First
# it wins the session's state, and then it changes the session.
# Returns 1 if it is the member of a group although $2 asks for an original.
restore_session() { # [session with the snapshot] [original]
	local snapshot_of="${1:-$RESTORE_SESSION}" only_original="$2" file status had_link="false"
	TARGET="${RESTORE_SESSION_ID:+$RESTORE_SESSION_ID:}"
	reset_session

	if [ -n "$TARGET" ]; then
		# Chosen before the state is read. So it can't be a pane of another restore that
		# ends in between.
		[ -n "$(get_tmux_option "$overwrite_option" "")" ] || OLD_PANE="$(only_pane)"
		read_state || { handled; return 0; }
		[ -z "$INTERRUPTED" ] || OLD_PANE=""
	fi

	[ ! -L "$(last_session_file "$snapshot_of")" ] || had_link="true"
	file="$(snapshot_last "$snapshot_of")"
	status=1
	if [ -z "$file" ] && [ "$had_link" != "true" ]; then
		release_untouched
		handled
		return 0
	fi
	ANY_SAVED="true"
	if [ "$RESTORE_AUTOMATIC" = "true" ] && [[ "$RESTORE_SESSION" =~ ^[0-9]+$ ]] && is_too_old "$file"; then
		release_untouched
		report "'$RESTORE_SESSION' was not restored: its snapshot is old, and the name is only a number. To get it back, press the restore key in it"
		handled
		return 0
	fi
	if [ -n "$file" ]; then
		load_snapshot "$file"
		status=$?
	elif [ -L "$(last_session_file "$snapshot_of")" ]; then
		status=2   # a link to a missing file stays only if there was no space to repair it
	fi
	if [ "$status" -ne 0 ]; then
		remove_work_folder
		report_not_loaded "$snapshot_of" "$status"
		handled
		return 0
	fi
	if ! layout_lines pane >/dev/null; then
		OLD_PANE=""
		if [ -n "$only_original" ]; then
			remove_work_folder
			return 1
		elif [ -z "$TARGET" ]; then
			restore_member "$file"
			return 0
		elif [ "$RESTORE_ALL" != "true" ] && [ "$RESTORE_AUTOMATIC" != "true" ]; then
			report "'$RESTORE_SESSION' was not restored: its snapshot is of a group member, without windows of its own. Close the session first, and restore it by name"
			remove_work_folder
			handled
			return 0
		fi
	fi
	# The snapshot decides what a new session is called.
	if [ -z "$TARGET" ] && [ "$RESTORE_SESSION" != "$SAVED_NAME" ]; then
		RESTORE_SESSION="$SAVED_NAME"
		if RESTORE_SESSION_ID="$(session_id_by_name "$RESTORE_SESSION")"; then
			remove_work_folder
			restore_session "$snapshot_of" "$only_original"
			return
		fi
	fi
	handled

	cache_tmux_default_command
	if [ -n "$TARGET" ]; then
		claim_session || { remove_work_folder; return 0; }
		run_hook "pre-restore-all"
		may_replace_old_pane || OLD_PANE=""
		EXISTING="$d$(tmux list-panes -s -t "$TARGET" -F "#{window_index}.#{pane_index} #{pane_id}
#{window_index} #{window_id}" 2>/dev/null |
			\grep -v " $OLD_PANE\$" | tr '\n' "$d")"
	else
		create_first_pane "$snapshot_of" || return 0
		run_hook "pre-restore-all"
	fi
	create_missing_panes
	while [ "$MISSING" -gt 0 ] && [ -z "$LOST" ] && wait_to_retry; do
		create_missing_panes
	done
	finish_session
	return 0
}

handled() {
	HANDLED+="$RESTORE_SESSION$d"
}

# Creates the session with its first pane. If that is not possible, it is reported, or the
# session that is live by now is restored, and this fails.
create_first_pane() { # session with the snapshot
	local status
	create_with_session first_saved_pane
	status=$?
	[ "$status" -ne 0 ] || return 0
	remove_work_folder
	if [ "$status" -eq 2 ]; then
		RESTORE_SESSION_ID="$(session_id_by_name "$RESTORE_SESSION")"
		restore_session "$1"
	fi
	return 1
}

first_saved_pane() {
	local _ window index title dir
	IFS="$f" read -r _ window index _ _ title dir _ <<< "$(layout_lines pane | head -1)"
	create_pane "$window" "$index" "$title" "$dir"
}

# Runs a command that creates the session, again if tmux fails. Reports why not, except
# for 2, which means that the session is live by now.
create_with_session() { # command...
	local status
	while :; do
		"$@"
		status=$?
		[ "$status" -eq 1 ] && wait_to_retry || break
	done
	case "$status" in
		1)
			if [ "$(tmux display-message -p "#{pid}" 2>/dev/null)" = "$SERVER_PID" ]; then
				report "'$RESTORE_SESSION' is unfinished: tmux could not create it"
			else
				report "'$RESTORE_SESSION' skipped: the tmux server has ended"
			fi ;;
		3) report "'$RESTORE_SESSION' is unfinished: this version of tmux can't give a session that name" ;;
		4) report "'$RESTORE_SESSION' skipped: it was closed" ;;
	esac
	return "$status"
}

# Restores a session that shares the windows of another one, its original. That one comes
# first, whatever its age.
restore_member() { # snapshot file
	local member="$SAVED_NAME" original id status _
	IFS="$f" read -r _ _ _ original <<< "$(layout_lines group | head -1)"
	remove_work_folder
	if ! id="$(session_id_by_name "$original")"; then
		RESTORE_SESSION="$original" RESTORE_SESSION_ID=""
		restore_session "" original
		id="$(session_id_by_name "$original")"
	fi
	RESTORE_SESSION="$member" RESTORE_SESSION_ID=""
	handled
	if [ -z "$id" ]; then
		report "'$member' was not restored: it belongs to a group, and the original '$original' is not there and can't be restored"
		return
	fi
	TARGET=""
	reset_session
	load_snapshot "$1"
	status=$?
	if [ "$status" -ne 0 ]; then
		report_not_loaded "$member" "$status"
	elif create_with_session create_session -t "$id:"; then
		run_hook "pre-restore-all"
		finish_session
	fi
	remove_work_folder
}

# Everything after the panes: windows, programs, focus, the final state and the report.
finish_session() {
	local state="done" name="$RESTORE_SESSION"
	if owns_session; then
		restore_window_properties
		run_hook "pre-restore-pane-processes"
		restore_programs
		owns_session && restore_focus
	fi
	if [ -z "$LOST" ]; then
		count_missing_panes
		if [ -n "$TEXT_LOST" ] || { [ "$MISSING" -gt 0 ] && [ -n "$CREATED_SESSION$INTERRUPTED" ]; } ||
			{ [ -n "$IDLE" ] && [ -n "$INTERRUPTED" ]; }; then
			state="unfinished"
		elif [ -n "$CREATED_SESSION$CREATED_PANES" ]; then
			state="done-$(date +%s)"
		else
			case "$STATE" in done*) state="$STATE" ;; esac
		fi
		session_state_set "$TARGET" "$OWN_STATE" "$state" || owns_session
	fi
	if [ -n "$LOST" ]; then
		report "'$name' skipped: $LOST during its restore"
	else
		[ "$MISSING" -eq 0 ] || report "'$name' is unfinished: $MISSING of its saved panes are missing"
		if [ -n "$IDLE" ] && [ -n "$INTERRUPTED" ]; then
			report "'$name' is unfinished: an earlier restore was interrupted, and these programs may not have been started: $IDLE"
		elif [ -n "$IDLE" ]; then
			KEPT="true"
			report "'$name' keeps its shell in the place of: $IDLE"
		fi
		[ -z "$TEXT_LOST" ] ||
			report "'$name' is unfinished: a saved text could not be prepared. Is the disk full?"
		[ -z "$NOT_TYPED" ] ||
			report "'$name': not started, because no shell was seen waiting in the pane: $NOT_TYPED"
		[ -z "$TOO_LONG" ] ||
			report "'$name': not started, because it is too long to be typed into the shell in the pane: $TOO_LONG"
		[ -z "$REFUSED" ] || report "'$name': not started, because it can't be typed safely: $REFUSED"
	fi
	remove_work_folder
	run_hook "post-restore-all"
}

# --- all sessions ---

# Restores every saved session that is not too old, one after the other.
restore_all_sessions() {
	local session file
	local -a sessions=() old=()
	while IFS= read -r session; do
		[ -z "$session" ] || sessions+=("$session")
	done < <(all_saved_session_names)
	for session in "${sessions[@]}"; do
		[[ "$HANDLED" != *"$d$session$d"* ]] || continue
		file="$(last_target "$session")"
		if [ -n "$file" ] && is_too_old "$file"; then
			old+=("$session")
			continue
		fi
		RESTORE_SESSION="$session"
		RESTORE_SESSION_ID="$(session_id_by_name "$session")"
		restore_session
	done
	# Only now: one of them can be the original of a group.
	for session in "${old[@]}"; do
		ANY_SAVED="true"
		[[ "$HANDLED" == *"$d$session$d"* ]] ||
			report "'$session' skipped: its snapshot is too old. To get it back, restore it by name"
	done
}

# From now on, automatic saves no longer wait for a startup restore, see autosave_allowed.
end_startup_restore() {
	local condition="#{&&:#{==:#{pid},$SERVER_PID},#{==:#{$startup_option},1}}"
	tmux if-shell -F "$condition" "set-option -g $startup_option done" 2>/dev/null
}

# The same after a run by hand, unless another one has started since.
BY_HAND=""
end_restore_by_hand() {
	on_server if-shell -F "#{==:#{$restoring_all_option},$BY_HAND}" "set-option -gu $restoring_all_option" 2>/dev/null
}

# Older versions set this hook to restore the focus once a client attached.
remove_deferred_focus_hook() {
	local hook _
	tmux show-hooks -g client-attached 2>/dev/null | \grep -F "_deferred_focus_restore" |
		while read -r hook _; do
			tmux set-hook -gu "$hook"
		done
}

main() {
	local done_message="Tmux restore complete!" none_message="Tmux persist file not found or empty!"
	supported_tmux_version_ok || return
	if [ "$RESTORE_DEFERRED_FOCUS" = "true" ]; then
		remove_deferred_focus_hook
		return
	fi
	if [ "$RESTORE_ALL" = "true" ]; then
		done_message="Tmux restore complete (all sessions)!"
		none_message="No saved tmux-persist sessions found!"
		if [ "$RESTORE_STARTUP" = "true" ]; then
			trap end_startup_restore EXIT
		else
			# Not @persist-startup: if this is interrupted, the startup restore may go on.
			BY_HAND="restoring-$$-$(date +%s)-all"
			trap end_restore_by_hand EXIT
			on_server set-option -g "$restoring_all_option" "$BY_HAND" 2>/dev/null
		fi
		restore_all_sessions
		end_startup_restore
	else
		show_output && start_spinner "Restoring..." ""
		restore_session
		show_output && stop_spinner
	fi
	[ "$KEPT" != "true" ] ||
		report "to start the program of a kept shell, run tmux kill-session in it, open the session again, and press the restore key if auto-restore is off"
	if [ -n "$REPORT" ]; then
		printf '%s\n' "$REPORT" | sed 's/^/tmux-persist: /' >&2
		# That the hook left an old session with a number alone has to be said.
		if show_output || [[ "$REPORT" == *"only a number"* ]]; then
			display_message "tmux-persist: ${REPORT//$'\n'/; }"
		fi
	elif show_output; then
		if [ "$ANY_SAVED" = "true" ]; then
			display_message "$done_message"
		else
			display_message "$none_message"
		fi
	fi
}
main
exit 0   # also if nobody saw the message, or tmux covers it with "returned 1"
