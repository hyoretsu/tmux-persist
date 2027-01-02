restore_pane_processes_enabled() {
	local restore_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	if [ "$restore_processes" == "false" ]; then
		return 1
	else
		return 0
	fi
}

# Prints the id that a list ("<tab>0.1 %5<tab>...") has for a place, or fails. Also for
# windows ("<tab>0 @5<tab>...").
pane_at() { # window.pane list
	local rest="${2#*$'\t'"$1 "}"
	[ "$rest" != "$2" ] && echo "${rest%%$'\t'*}"
}

# Types a saved command into the pane that this restore created for it, if the command is
# on the list. Returns
#   1  not now: the pane is in use, or its shell is not ready yet
#   2  the command can't be typed safely
#   3  the pane is gone
#   4  not now: the command is too long for the shell as it is now
#   5  its lines together are too long for the shell
restore_pane_process() { # command session window pane dir ["true" for the last try]
	local text
	process_should_be_restored "$1" || return 0
	text="$(command_to_type "$1" "$5")" || return 2
	_type_command "$(pane_at "$3.$4" "$CREATED_PANES")" "$text" "$6"
}

# Prints a pane's terminal, the process that it was started with, and the default-command.
pane_terminal() { # pane
	tmux display-message -p -t "$1" "#{pane_tty} #{pane_pid} #{default-command}" 2>/dev/null
}

# Prints the process of the pane's shell. Some shells, such as tcsh, don't replace
# themselves by the default-command that tmux lets them run, but wait for it.
_pane_shell() { # pid default-command
	local args child=""
	if [ -n "$2" ]; then
		args="$(ps -ww -o args= -p "$1" 2>/dev/null)"
		[[ "$args" != *" -c $2" ]] || child="$(pgrep -P "$1")"
	fi
	[[ "$child" =~ ^[0-9]+$ ]] && echo "$child" || echo "$1"
}

# 0: nothing but the pane's own shell runs on its terminal, 1: something does,
# 2: that can't be checked.
runs_nothing_else() { # terminal pid default-command
	local pids pid shell
	[ -n "$1" ] && [ -n "$2" ] && pids="$(ps -o pid= -t "${1#/dev/}" 2>/dev/null)" || return 2
	pids=" $(echo $pids) "
	[[ "$pids" == *" $2 "* ]] || return 2
	[ "$pids" != " $2 " ] || return 0
	shell="$(_pane_shell "$2" "$3")"
	for pid in $pids; do
		[ "$pid" = "$2" ] || [ "$pid" = "$shell" ] || return 1
	done
}

is_shell() { # name default-shell
	case "$1" in
		sh|bash|zsh|fish|dash|ksh|tcsh|csh) ;;
		*) [ -n "$1" ] && [ "$1" = "${2##*/}" ] ;;
	esac
}

# True if the command is on the list of programs to restore.
process_should_be_restored() { # command
	_restore_all_processes || _process_on_the_restore_list "$1"
}

# The pane's shell parses what is typed, so every part that comes from the snapshot is
# quoted. Only inline strategies, which the user wrote, are typed as they are. Fails if the
# command can't be typed safely.
command_to_type() { # command dir
	local pane_full_command="$1" dir="$2" inline_strategy strategy_file strategy_command
	inline_strategy="$(_get_inline_strategy "$pane_full_command")" || return # might not be defined
	if [ -n "$inline_strategy" ]; then
		# check for additional "expansion" of inline strategy, e.g. `vim` to `vim -S`
		if _strategy_exists "$inline_strategy"; then
			strategy_file="$(_get_strategy_file "$inline_strategy")"
			inline_strategy="$("$strategy_file" "$pane_full_command" "$dir")"
			inline_strategy="$(_quote_saved_words "$inline_strategy" "$pane_full_command")" || return
		fi
		printf '%s\n' "$inline_strategy"
	elif _strategy_exists "$pane_full_command"; then
		strategy_file="$(_get_strategy_file "$pane_full_command")"
		strategy_command="$("$strategy_file" "$pane_full_command" "$dir")"
		_quote_saved_words "$strategy_command" "$pane_full_command"
	else
		# just invoke the saved command
		_quote_saved_words "$pane_full_command" "$pane_full_command"
	fi
}

# private functions below

# True if the pane shows its shell, ready for a command. A program that the shell runs in
# the background does not matter, because some prompts keep one.
# Sets PANE_SHELL to what runs, and PANE_TERMINAL. Returns 3 if the pane is gone.
PANE_SHELL=""
PANE_TERMINAL=""
_shell_is_ready() { # pane
	local id pid mode default_shell default_command foreground
	{
		read -r id PANE_TERMINAL pid mode
		IFS= read -r PANE_SHELL
		IFS= read -r default_shell
		IFS= read -r default_command
	} <<< "$(on_server display-message -p -t "$1" "#{pane_id} #{pane_tty} #{pane_pid} #{pane_in_mode}
#{pane_current_command}
#{default-shell}
#{default-command}" 2>/dev/null)"
	[ "$id" = "$1" ] || return 3
	[ "$mode" = 0 ] || return 1
	# The default-command can name a shell that is not on the list.
	is_shell "$PANE_SHELL" "$default_shell" ||
		{ [ -n "$PANE_SHELL" ] && [[ " ${TMUX_DEFAULT_COMMAND//\// } " == *" $PANE_SHELL "* ]]; } || return 1
	runs_nothing_else "$PANE_TERMINAL" "$pid" "$default_command"
	[ $? -eq 1 ] || return 0
	foreground="$(ps -o tpgid= -p "$pid" 2>/dev/null | tr -d ' ')"
	if [ -n "$foreground" ]; then
		[ "$foreground" = "$(_pane_shell "$pid" "$default_command")" ]
	else
		# It can't be told. A new session of the hook is treated as in may_replace_old_pane.
		[ "$RESTORE_ORIGIN" = "hook" ]
	fi
}

# As long as no line editor runs, the terminal drops the rest of a line that is longer
# than this. Some shells have none, and the others start it late.
_has_long_line() { # text
	local limit=1023
	[ "$(uname)" != "Linux" ] || limit=4095
	printf '%s\n' "$1" | tr '\r' '\n' | LC_ALL=C awk -v limit="$limit" 'length($0) > limit { found = 1 } END { exit !found }'
}

_has_line_editor() { # terminal
	[[ ! "$(stty -a < "$1")" =~ (^|[[:space:]])icanon ]]
}

# Types a command into a pane that this restore created. The user can have started to use
# the pane, so its shell is checked right before. tmux checks again what it can, in the
# same call.
# A shell with a line editor lets the terminal collect the other lines while the first one
# runs, so all of them together must not be too long. A shell that is still starting looks
# like one without a line editor, which gets such lines only at the last try. Once a dash
# has waited that long, later ones of this run get them at once. Others don't: bash and zsh
# can take longer than that to start.
# The text goes through a buffer, because send-keys types into every pane of a window with
# synchronize-panes. It is there only during that one call, so it never stays behind.
# Returns 1, 3, 4 and 5 like restore_pane_process.
DASH_HAS_WAITED=""
_type_command() { # pane text ["true" for the last try]
	local unused long="" together="" raw="" buffer="persist-$$"
	# Newer versions change control characters without "-S".
	[[ "$(tmux list-commands paste-buffer 2>/dev/null)" != *"S]"* ]] || raw="-S"
	! _has_long_line "$2" || long="true"
	[[ "$2" != *[$'\r\n']* ]] || ! _has_long_line "${2//[$'\r\n']/ }" || together="true"
	_shell_is_ready "$1" || return
	[ -z "$long" ] || _has_line_editor "$PANE_TERMINAL" || return 4
	if [ -n "$together" ]; then
		! _has_line_editor "$PANE_TERMINAL" || return 5
		[ "$PANE_SHELL" != "dash" ] || [ -z "$3" ] || DASH_HAS_WAITED="true"
		[ -n "$3" ] || { [ "$PANE_SHELL" = "dash" ] && [ -n "$DASH_HAS_WAITED" ]; } || return 1
	fi
	unused="#{&&:#{==:#{pane_id} #{pane_in_mode} #{?pane_dead,1,0},$1 0 0},#{==:#{pane_current_command},$PANE_SHELL}}"
	call_printed typed "$(printf '%s\r' "$2" | on_server load-buffer -b "$buffer" - "$THEN" if-shell -F -t "$1" "$unused" \
		"$(tmux_command paste-buffer -d -r $raw -b "$buffer" -t "$1" "$THEN" display-message -p "persist-typed-$$")" \
		"$(tmux_command delete-buffer -b "$buffer")" 2>/dev/null)"
}

# Prints $1, text taken from the saved command $2, so that any shell (bash, zsh,
# fish, dash, tcsh) reads each word literally. Words made only of safe characters
# are printed as they are.
#
# Fails on control characters: typed into a pane they are key presses, whatever
# the quotes around them. So are the bytes of other non-ASCII characters where the
# locale is not UTF-8, e.g. tcsh deletes a word on the second byte of "\303\210".
#
# The save strategies lose the original quotes, so words are split at spaces. The
# exception is linux_procfs, which saves bash's "%q " output. If $2 looks like
# that, $1 is unescaped. Whichever way the text is read, every word is checked and
# quoted the same.
_quote_saved_words() {
	printf '%s\n' "$2" "$1" | LC_ALL=C awk -v charmap="$(locale charmap 2>/dev/null)" '
		function end_word(   i, c, quoted, rest) {
			if (!in_word) return
			rest = word
			if (charmap == "UTF-8") {
				# Complete characters only: a shell reads the bytes of any other
				# sequence one by one. \302\200 to \302\237 are control characters.
				gsub(/\302[\240-\277]|[\303-\337][\200-\277]/, " ", rest)
				gsub(/\340[\240-\277][\200-\277]|\355[\200-\237][\200-\277]|[\341-\354\356\357][\200-\277][\200-\277]/, " ", rest)
				gsub(/\360[\220-\277][\200-\277][\200-\277]|[\361-\363][\200-\277][\200-\277][\200-\277]|\364[\200-\217][\200-\277][\200-\277]/, " ", rest)
			}
			if (rest ~ /[\001-\037\177-\377]/) failed = 1
			# Unsafe only in some places: "=" and "%" first in a word, "=" in the
			# command name (an assignment), "==" and ":=" (zsh).
			if (word ~ /^[A-Za-z0-9_@%+=:,.\/-]+$/ && word !~ /^[=%]|==|:=/ && (count || word !~ /=/)) {
				quoted = word
			} else {
				# \047 is a single quote. fish reads backslashes inside single
				# quotes and tcsh reads "!" there, so both go outside, escaped.
				for (i = 1; i <= length(word); i++) {
					c = substr(word, i, 1)
					quoted = quoted (index("\047\\!", c) ? "\047\\" c "\047" : c)
				}
				quoted = "\047" quoted "\047"
			}
			line = line (count++ ? " " : "") quoted
			word = ""
			in_word = 0
		}
		NR == 1 {
			escaped = /^((\\[] !"#$&\047()*,;<>?[\\^`{|}~]|\$\047([^\047\\]|\\.)*\047|\047\047|[^] !"$&\047()*;<>?[\\^`{|}])+ )+$/
			next
		}
		NR > 2 { failed = 1; exit }
		{
			for (i = 1; i <= length($0); i++) {
				c = substr($0, i, 1)
				if (c == " " && !ansi) { end_word(); continue }
				in_word = 1
				if (escaped && c == "\\") {
					c = substr($0, ++i, 1)
					# In $\047...\047 only bytes from \200 and punctuation are
					# accepted: the others are control characters.
					if (ansi && substr($0, i, 3) ~ /^[23][0-7][0-7]$/) {
						c = sprintf("%c", c * 64 + substr($0, i + 1, 1) * 8 + substr($0, i + 2, 1))
						i += 2
					} else if (ansi && c !~ /[\\\047"?]/) { failed = 1; exit }
				} else if (escaped && c == "$" && !ansi) {
					ansi = 1; i++; c = ""
				} else if (escaped && c == "\047") {
					ansi = 0; c = "" # the end of it, or half of an empty word
				}
				word = word c
			}
			if (ansi) failed = 1
			end_word()
		}
		END { if (failed) exit 1; print line }
	'
}

_restore_all_processes() {
	local restore_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	if [ "$restore_processes" == ":all:" ]; then
		return 0
	else
		return 1
	fi
}

_process_on_the_restore_list() {
	local pane_full_command="$1"
	# TODO: make this work without eval
	set -f # "*" in an inline strategy is not a file name pattern
	eval set -- $(_restore_list)
	set +f
	local proc
	local match
	for proc in "$@"; do
		match="$(_get_proc_match_element "$proc")"
		if _proc_matches_full_command "$pane_full_command" "$match"; then
			return 0
		fi
	done
	return 1
}

_proc_matches_full_command() {
	local pane_full_command="$1"
	local match="$2"
	if _proc_starts_with_tildae "$match"; then
		match="$(remove_first_char "$match")"
		# regex matching the command makes sure `$match` string is somewhere in the command string
		if [[ "$pane_full_command" =~ ($match) ]]; then
			return 0
		fi
	else
		# regex matching the command makes sure process is a "word"
		if [[ "$pane_full_command" =~ (^${match} ) ]] || [[ "$pane_full_command" =~ (^${match}$) ]]; then
			return 0
		fi
		# Same check against the executable's basename, so an absolute-path
		# launch (e.g. `/opt/claude-code/bin/claude`, produced when a small PATH
		# wrapper exec's the real binary) still matches a bare entry like
		# `claude` on the restore list.
		local command_basename="$(_command_basename "$pane_full_command")"
		if [[ "$command_basename" =~ (^${match} ) ]] || [[ "$command_basename" =~ (^${match}$) ]]; then
			return 0
		fi
	fi
	return 1
}

_get_proc_match_element() {
	echo "$1" | sed "s/${inline_strategy_token}.*//"
}

_get_proc_restore_element() {
	echo "$1" | sed "s/.*${inline_strategy_token}//"
}

# given full command: 'ruby /Users/john/bin/my_program arg1 arg2'
# and inline strategy: '~bin/my_program->my_program *'
# returns: 'arg1 arg2'
_get_command_arguments() {
	local pane_full_command="$1"
	local match="$2"
	if _proc_starts_with_tildae "$match"; then
		match="$(remove_first_char "$match")"
	fi
	# The delimiter is a control character, as $match may contain any other.
	local delimiter=$'\002'
	printf '%s\n' "$pane_full_command" | sed "s${delimiter}^.*${match}[^ ]* *${delimiter}${delimiter}"
}

_get_proc_restore_command() {
	local pane_full_command="$1"
	local proc="$2"
	local match="$3"
	local restore_element="$(_get_proc_restore_element "$proc")"
	if [[ "$restore_element" =~ " ${inline_strategy_arguments_token}" ]]; then
		# replaces "*" with command arguments
		local command_arguments
		command_arguments="$(_get_command_arguments "$pane_full_command" "$match")" || return
		command_arguments="$(_quote_saved_words "$command_arguments" "$pane_full_command")" || return
		local before="${restore_element%%"$inline_strategy_arguments_token"*}"
		local after="${restore_element#*"$inline_strategy_arguments_token"}"
		# Quotes don't protect the arguments if "*" may itself be inside quotes.
		case "$command_arguments" in
			*\'*) case "$before" in *[\'\"\`\\]*) return 1 ;; esac ;;
		esac
		printf '%s\n' "${before}${command_arguments}${after}"
	else
		echo "$restore_element"
	fi
}

_restore_list() {
	local user_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	local default_processes="$(get_tmux_option "$default_proc_list_option" "$default_proc_list")"
	if [ -z "$user_processes" ]; then
		# user didn't define any processes
		echo "$default_processes"
	else
		echo "$default_processes $user_processes"
	fi
}

_proc_starts_with_tildae() {
	[[ "$1" =~ (^~) ]]
}

_get_inline_strategy() {
	local pane_full_command="$1"
	# TODO: make this work without eval
	set -f # "*" in an inline strategy is not a file name pattern
	eval set -- $(_restore_list)
	set +f
	local proc
	local match
	for proc in "$@"; do
		if [[ "$proc" =~ "$inline_strategy_token" ]]; then
			match="$(_get_proc_match_element "$proc")"
			if _proc_matches_full_command "$pane_full_command" "$match"; then
				_get_proc_restore_command "$pane_full_command" "$proc" "$match" || return
			fi
		fi
	done
}

_strategy_exists() {
	local pane_full_command="$1"
	local strategy="$(_get_command_strategy "$pane_full_command")"
	if [ -n "$strategy" ]; then # strategy set?
		local strategy_file="$(_get_strategy_file "$pane_full_command")"
		[ -e "$strategy_file" ] # strategy file exists?
	else
		return 1
	fi
}

_get_command_strategy() {
	local pane_full_command="$1"
	local command="$(_just_command "$pane_full_command")"
	local strategy="$(_get_strategy_option "$command")"
	if [ -z "$strategy" ]; then
		# Fall back to the executable's basename so an absolute-path launch
		# (exec-wrapper packaging) resolves the strategy registered for the
		# bare command name (e.g. `claude` -> `claude_session.sh`).
		local command_basename="$(_command_basename "$pane_full_command")"
		if [ "$command_basename" != "$command" ]; then
			strategy="$(_get_strategy_option "$command_basename")"
		fi
	fi
	echo "$strategy"
}

# tmux expands formats in an option's name, so "#(cmd)" in it runs cmd.
_get_strategy_option() {
	case "$1" in
		*[!A-Za-z0-9_./+@-]*) ;;
		*) get_tmux_option "${restore_process_strategy_option}$1" "" ;;
	esac
}

_just_command() {
	echo "$1" | cut -d' ' -f1
}

# Basename of the command being run (first token of the full command), so
# matching and strategy lookup work whether the pane was launched as a bare
# command (`claude`) or via an absolute path (`/opt/.../claude`).
_command_basename() {
	local command="$(_just_command "$1")"
	echo "${command##*/}"
}

_get_strategy_file() {
	local pane_full_command="$1"
	local strategy="$(_get_command_strategy "$pane_full_command")"
	# Strategy files are named by the bare command (`claude_session.sh`), so use
	# the basename even when the pane was launched by absolute path.
	local command="$(_command_basename "$pane_full_command")"
	echo "$CURRENT_DIR/../strategies/${command}_${strategy}.sh"
}
