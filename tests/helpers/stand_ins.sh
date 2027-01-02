#!/usr/bin/env bash
#
# Stand-ins for the external tools the plugin calls. They log every call, can hold
# one at a named gate, run a script next to it, or make it fail. Source this after
# test_helpers.sh.
#
# A stand-in that reaches another stand-in would multiply without end. So:
#   - the real path of every tool is found before the folder is on any PATH, and is
#     written into the stand-in;
#   - a stand-in calls everything by full path;
#   - a stand-in that finds the marker SI_ACTIVE set runs nothing and exits 97;
#   - a run that makes more than SI_CAP calls gets exit code 98 from then on.
# Each of these fails the case in si_check.
#
# Never start a tmux server through the stand-in: every pane and hook would inherit
# the marker. Use si_server.

SI_TOOLS="tmux touch mv ln rm readlink find stat tar date ps"
SI_DIR=""

# Makes the stand-ins in <folder>/bin. Sets SI_DIR, and exports SI_REAL_<tool>.
si_setup() { # folder
	local dir="$1" tool real
	case "$dir" in /*) ;; *) echo "si_setup: not an absolute path: $dir" >&2; exit 1 ;; esac
	/bin/mkdir -p "$dir/bin" "$dir/control" || exit 1
	for tool in $SI_TOOLS; do
		real="$(type -P "$tool")"
		case "$real" in
			"$dir"/*) real="" ;;
			/*) ;;
			*) real="" ;;
		esac
		if [ -z "$real" ] || [ ! -x "$real" ] ||
			/usr/bin/head -c 300 "$real" | LC_ALL=C /usr/bin/grep -q SI_ACTIVE; then
			echo "si_setup: no real $tool in PATH" >&2
			exit 1
		fi
		export "SI_REAL_$tool=$real"
	done
	SI_DIR="$dir"
	local date_style="gnu"
	[ "$("$SI_REAL_date" -r 0 +%s 2>/dev/null)" = 0 ] && date_style="bsd"
	local lsof pgrep
	lsof="$(type -P lsof)"
	pgrep="$(type -P pgrep)"
	_si_write_common "$dir/common.sh"
	for tool in $SI_TOOLS; do
		real="SI_REAL_$tool"
		{
			printf '#!/bin/bash\n'
			printf '[ -z "$SI_ACTIVE" ] || { echo "%s $*" >> %q; exit 97; }\n' "$tool" "$dir/control/nested"
			printf 'export SI_ACTIVE=1\n'
			printf 'T=%q R=%q C=%q\n' "$tool" "${!real}" "$dir/control"
			printf 'READLINK=%q TAR=%q DATE=%q DATE_STYLE=%q LSOF=%q PGREP=%q\n' \
				"$SI_REAL_readlink" "$SI_REAL_tar" "$SI_REAL_date" "$date_style" "$lsof" "$pgrep"
			printf '. %q\n' "$dir/common.sh"
		} > "$dir/bin/$tool"
		/bin/chmod +x "$dir/bin/$tool"
	done
}

# What all stand-ins do after the marker check. T: tool, R: its real path, C: folder
# with the gates, faults and logs.
_si_write_common() { # file
	/bin/cat > "$1" <<'COMMON'
run="${SI_RUN:--}"
args="$*"
[ "$T" = tmux ] && [ "$1" = -u ] && { args="${args#-u}"; args="${args# }"; }
line="$T $args"
line="${line//$'\n'/ }"
printf '%s %s\n' "$$" "$line" >> "$C/log.$run"

number=0 total=0 mine=0
while read -r pid tool _; do
	total=$((total + 1))
	[ "$tool" = tmux ] || number=$((number + 1))
	[ "$pid" = "$$" ] && mine=$number
done < "$C/log.$run"
if [ "$total" -gt "${SI_CAP:-1000}" ]; then
	echo "$run: $line" >> "$C/capped"
	exit 98
fi

refuse() {
	echo "$run: $line ($1)" >> "$C/refused"
	echo "$T: refused by the stand-in: $1" >&2
	exit 96
}

inside_guard() { # socket
	local folder
	[ -n "$1" ] && [ ! -L "$1" ] || return 1
	case "$1" in /*) ;; *) return 1 ;; esac
	folder="$(cd -P "${1%/*}/" 2>/dev/null && pwd -P)" || return 1
	case "$folder/" in "$guard"/*) return 0 ;; esac
	return 1
}

check_guard() {
	local socket="${TMUX%%,*}" flags rest
	while [ "$#" -gt 0 ]; do
		case "$1" in --) break ;; -?*) flags="${1#-}" ;; *) break ;; esac
		shift
		while [ -n "$flags" ]; do
			rest="${flags#?}"
			case "$flags" in
				V*) return ;; # asks no server
				[cfLST]*)
					[ -n "$rest" ] || { rest="$1"; shift; }
					case "$flags" in
						S*) socket="$rest" ;;
						L*) refuse "socket given by name" ;;
					esac
					break ;;
			esac
			flags="$rest"
		done
	done
	[ -n "$socket" ] || refuse "neither TMUX nor -S"
	inside_guard "$socket" || refuse "socket outside the test folder"
}
if [ "$T" = tmux ] && [ -f "$C/guard" ]; then
	guard="$(<"$C/guard")"
	check_guard "$@"
fi

ps_mode=real ps_table=""
if [ "$T" = ps ] && [ -f "$C/ps" ]; then
	{ IFS= read -r ps_mode; IFS= read -r ps_table; } < "$C/ps"
	if [ "$ps_mode" = terminal ]; then
		case " $* " in
			*" -t"*) [[ "$#" = 4 && "$1 $2 $3" = "-o pid= -t" && "$4" != /dev/* ]] ||
				refuse "expected: ps -o pid= -t <terminal without /dev/>" ;;
		esac
	fi
fi

# Reads <folder>/rule and tells whether it is for this call.
matches() { # folder when
	[ -f "$1/rule" ] || return 1
	{ IFS= read -r rule_run; IFS= read -r rule_when; IFS= read -r rule_pattern; IFS= read -r rule_extra; IFS= read -r rule_times; } < "$1/rule"
	[ "$rule_run" = "$run" ] && [ "$rule_when" = "$2" ] || return 1
	case "$rule_pattern" in
		'#'*) [ "$T" != tmux ] && [ "${rule_pattern#?}" = "$mine" ] ;;
		*) [[ "$line" == $rule_pattern ]] ;;
	esac
}

claim() { # folder times
	local i=1
	[ -n "$2" ] || return 0
	while [ "$i" -le "$2" ]; do
		/bin/mkdir "$1/used.$i" 2>/dev/null && return 0
		i=$((i + 1))
	done
	return 1
}

find_gate() { # when
	local folder
	for folder in "$C"/hold.*; do
		matches "$folder" "$1" && /bin/mkdir "$folder/claimed" 2>/dev/null && { gate="$folder"; return 0; }
	done
	return 1
}

hold() {
	local start=$SECONDS
	# Without a trap, bash ignores an INT that comes just as "sleep" ends.
	trap 'trap - INT; kill -INT $$' INT
	printf '%s\n' "$line" > "$gate/reached.new"
	/bin/mv "$gate/reached.new" "$gate/reached"
	while [ -d "$gate" ] && [ ! -e "$gate/go" ]; do
		/bin/sleep 0.02
		if [ $((SECONDS - start)) -gt "${SI_HOLD_LIMIT:-15}" ]; then
			echo "${gate##*/hold.}: $line" >> "$C/timeout"
			break
		fi
	done
	trap - INT
}

run_action() {
	/bin/bash "$1" "${@:2}" >> "$C/action.out" 2>&1 ||
		echo "$line (exit code $?): $(/usr/bin/tail -1 "$C/action.out")" >> "$C/action.failed"
}

output_file() {
	local argument position=0 next=false
	if [ "$T" = tar ]; then
		for argument in "$@"; do
			[ "$next" = false ] || { printf '%s' "$argument"; return; }
			case "$position$argument" in 0[a-z]*f|?-f|?-[a-z]*f) next=true ;; esac
			position=1
		done
	else
		printf '%s' "${!#}"
	fi
}

fail() { # how
	local file
	case "$1" in
		nothing) return 0 ;;
		partial)
			file="$(output_file "${@:2}")"
			case "$file" in ""|-) printf 0123456789 ;; *) printf 0123456789 > "$file" ;; esac ;;
	esac
	echo "$T: No space left on device" >&2
	return 1
}

# Without a start time in the table, one that is asked for can't be told.
ps_from_table() { # pid
	local pid command start="" answer="" column
	while read -r pid command; do
		[ "$pid" = "$1" ] || continue
		[[ "$command" != @* ]] || { start="${command%% *}"; start="${start#@}"; command="${command#* }"; }
		case "$args" in
			*etime*|*lstart*)
				for column in $(ps_columns); do
					case "$column" in
						etime) column="$(elapsed_since "$start")" || return ;;
						lstart) column="$(start_date "$start")" || return ;;
						args|command) column="$command" ;;
						*) return 1 ;;
					esac
					answer="$answer${answer:+ }$column"
				done
				command="$answer" ;;
		esac
		case "$args" in *=*) ;; *) echo COMMAND ;; esac
		printf '%s\n' "$command"
		return 0
	done < "$ps_table"
	return 1
}
ps_columns() { # the names after each -o
	local word next=false
	for word in $args; do
		case "$word" in
			-o) next=true; continue ;;
			-o*) word="${word#-o}" ;;
			*) $next || continue ;;
		esac
		next=false
		word="${word//=/}"
		printf '%s\n' "${word//,/ }"
	done
}
elapsed_since() { # epoch, as "ps -o etime": [[days-]hours:]minutes:seconds
	local seconds
	[ -n "$1" ] || return 1
	seconds=$(( $(now) - $1 ))
	[ "$seconds" -lt 86400 ] || printf '%02d-' $((seconds / 86400))
	[ "$seconds" -lt 3600 ] || printf '%02d:' $((seconds % 86400 / 3600))
	printf '%02d:%02d' $((seconds % 3600 / 60)) $((seconds % 60))
}
start_date() { # epoch
	[ -n "$1" ] || return 1
	if [ "$DATE_STYLE" = bsd ]; then LC_ALL=C "$DATE" -r "$1" '+%a %b %e %T %Y'; else LC_ALL=C "$DATE" -d "@$1" '+%a %b %e %T %Y'; fi
}
now() { # by the clock that the run sees
	local value="+0"
	[ ! -f "$C/clock.epoch" ] || value="$(<"$C/clock.epoch")"
	case "$value" in [+-]*) value=$(( $("$DATE" +%s) + value )) ;; esac
	echo "$value"
}

ps_pid() { # prints the process asked for with -p
	while [ "$#" -gt 0 ]; do
		case "$1" in
			-o|-O|-t|-u|-U|-g|-G) shift ;;
			-o*|-t*) ;;
			-*p) printf '%s' "$2"; return ;;
			-p*) printf '%s' "${1#-p}"; return ;;
		esac
		shift
	done
	return 1
}

processes_of_terminal() { # terminal
	local pids new all=""
	# Without this check lsof would list every process that uses a device.
	[ -n "$1" ] || return 1
	pids="$("$LSOF" -t "/dev/$1" 2>/dev/null)"
	while [ -n "$pids" ]; do
		new=""
		for pid in $pids; do
			case " $all " in *" $pid "*) continue ;; esac
			all="$all $pid"
			new="$new $("$PGREP" -P "$pid")"
		done
		pids="${new//[[:space:]]/ }"
		pids="${pids#"${pids%%[! ]*}"}"
	done
	[ -n "$all" ] || return 1
	printf '%s\n' $all
}

call() {
	local offset value pid rc
	[ -z "$fault" ] || { fail "$fault" "$@"; return; }
	case "$T" in
		date)
			if [ "$#" = 1 ] && [ "$1" = "+%Y%m%dT%H%M%S" ] && [ -f "$C/clock.names" ]; then
				offset="$(<"$C/clock.names")"
				value=$(( $("$R" +%s) + offset ))
				if [ "$DATE_STYLE" = bsd ]; then "$R" -r "$value" "$1"; else "$R" -d "@$value" "$1"; fi
				return
			elif [ "$#" = 1 ] && [ "$1" = "+%s" ] && [ -f "$C/clock.epoch" ]; then
				value="$(<"$C/clock.epoch")"
				case "$value" in [+-]*) value=$(( $("$R" +%s) + value )) ;; esac
				echo "$value"
				return
			fi ;;
		ps)
			if [ "$ps_mode" = fail ]; then
				echo "ps: Operation not permitted" >&2
				return 126
			fi
			if [ -n "$ps_table" ] && pid="$(ps_pid "$@")"; then
				ps_from_table "$pid"
				return
			fi
			if [ "$ps_mode" = terminal ] && [[ " $* " == *" -t "* ]]; then
				"$R" "$@" 2>/dev/null
				rc=$?
				[ "$rc" = 126 ] || return "$rc"
				[ -z "$CI" ] && [ -n "$LSOF" ] && [ -n "$PGREP" ] || refuse "the real ps does not work"
				processes_of_terminal "$4"
				return
			fi ;;
	esac
	"$R" "$@"
}

wrong_last() { # prints the links in the audited folder that name no complete snapshot
	local link target file
	for link in "$audited"/*_last; do
		[ -L "$link" ] || continue
		target="$("$READLINK" "$link")" || continue
		file="$audited/$target"
		case "$file" in
			*.tgz) [ -n "$("$TAR" xzOf "$file" ./layout 2>/dev/null)" ] && "$TAR" tzf "$file" >/dev/null 2>&1 ;;
			*) [ -s "$file" ] && "$TAR" tzf "${file%.*}_pane_contents.tgz" >/dev/null 2>&1 ;;
		esac || echo "${link##*/} -> $target"
	done
}

audit() {
	local audited wrong
	[ -f "$C/audit" ] || return
	case "$T" in mv|ln|rm) ;; *) return ;; esac
	audited="$(<"$C/audit")"
	[ -n "$(wrong_last)" ] || return
	/bin/sleep 0.05
	wrong="$(wrong_last)"
	[ -z "$wrong" ] || echo "$run: after $line: ${wrong//$'\n'/, }" >> "$C/audit.wrong"
}

fault="" gate=""
for folder in "$C"/act.*; do
	matches "$folder" before && action="$rule_extra" && claim "$folder" "$rule_times" && run_action "$action" "$@"
done
find_gate before && { hold; gate=""; }
for folder in "$C"/fail.*; do
	matches "$folder" before && fault="$rule_extra" && { claim "$folder" "$rule_times" && break; fault=""; }
done

later=()
for folder in "$C"/act.*; do
	matches "$folder" after && action="$rule_extra" && claim "$folder" "$rule_times" && later[${#later[@]}]="$action"
done
find_gate after
if [ -z "$gate" ] && [ "${#later[@]}" = 0 ]; then
	call "$@"
	rc=$?
	audit
	exit "$rc"
fi
kept="$C/out.$$"
call "$@" > "$kept"
rc=$?
audit
[ "${#later[@]}" = 0 ] || for action in "${later[@]}"; do run_action "$action" "$@"; done
[ -z "$gate" ] || hold
/bin/cat "$kept"
/bin/rm -f "$kept"
exit "$rc"
COMMON
}

_si_rule() { # folder run when pattern [extra] [times]
	printf '%s\n' "$2" "$3" "$4" "$5" "$6" > "$1/rule.new"
	/bin/mv "$1/rule.new" "$1/rule"
}

_si_new() { # kind
	local i=1 folder
	while :; do
		folder="$SI_DIR/control/$1.$(printf '%03d' "$i")"
		/bin/mkdir "$folder" 2>/dev/null && { echo "$folder"; return; }
		i=$((i + 1))
		[ "$i" -lt 1000 ] || return 1
	done
}

# Replaces the current process by the command, which finds the stand-ins first.
si_exec() { # run command...
	export SI_RUN="$1" PATH="$SI_DIR/bin:$PATH"
	unset SI_ACTIVE
	shift
	exec "$@"
}

# The real tmux, for a server whose hooks and keys find the stand-ins.
si_server() { # tmux arguments...
	( unset SI_RUN SI_ACTIVE; PATH="$SI_DIR/bin:$PATH" "$SI_REAL_tmux" "$@" )
}

si_hold() { # gate run before|after pattern
	/bin/mkdir "$SI_DIR/control/hold.$1" || { _ko "gate $1 is armed twice"; return 1; }
	_si_rule "$SI_DIR/control/hold.$1" "$2" "$3" "$4"
}

# With a process number it gives up as soon as that process has ended.
si_wait() { # gate [pid]
	local folder="$SI_DIR/control/hold.$1" start=$SECONDS ended
	while :; do
		ended=false
		[ -z "$2" ] || kill -0 "$2" 2>/dev/null || ended=true
		[ ! -e "$folder/reached" ] || return 0
		/bin/sleep 0.02
		if $ended || [ $((SECONDS - start)) -gt "${SI_WAIT_LIMIT:-10}" ]; then
			: > "$folder/missed"
			_ko "gate $1 not reached"
			return 1
		fi
	done
}

si_go() { : > "$SI_DIR/control/hold.$1/go"; } # gate

# Before anything in the folder is deleted.
_si_check_folder() {
	case "$SI_DIR" in /*) ;; *) false ;; esac &&
		[ -f "$SI_DIR/common.sh" ] && [ -d "$SI_DIR/control" ] && [ ! -L "$SI_DIR/control" ] && [ -O "$SI_DIR/control" ] && return
	echo "stand-ins: not a folder of si_setup: '$SI_DIR'" >&2
	exit 1
}

si_drop() { # gate
	_si_check_folder
	/bin/rm -r "$SI_DIR/control/hold.$1"
}

si_next() { # old new run before|after pattern [pid]
	si_hold "$2" "$3" "$4" "$5"
	si_go "$1"
	si_wait "$2" "$6"
}

# The script gets the arguments of the call. It must call tools as "$SI_REAL_<tool>"
# or by full path, and can't start plugin scripts, because the marker is set.
si_act() { # run before|after pattern script [times]
	_si_rule "$(_si_new act)" "$1" "$2" "$3" "$4" "$5"
}

si_fail() { # run pattern fail|partial|nothing [once]
	local times=""
	[ "$4" = once ] && times=1
	_si_rule "$(_si_new fail)" "$1" before "$2" "$3" "$times"
}

si_clock() { # names <seconds> | epoch <number>|+<seconds>|-<seconds>|real
	local file="$SI_DIR/control/clock.$1"
	if [ "$2" = real ]; then
		/bin/rm -f "$file"
	else
		echo "$2" > "$file.new"
		/bin/mv "$file.new" "$file"
	fi
}

# terminal: answers "ps -o pid= -t <terminal>" where ps is blocked too, and refuses
# any other call with -t. A line of the table is "<pid> <command>", or "<pid> @<epoch> <command>"
# with the time when the process was started.
si_ps() { # real | table <file> | fail | terminal [table file]
	if [ "$1" = real ]; then
		/bin/rm -f "$SI_DIR/control/ps"
	else
		printf '%s\n' "$1" "$2" > "$SI_DIR/control/ps"
	fi
}

# From now on the stand-in for tmux refuses a call without TMUX and -S, or with a
# socket outside the folder. Stays on after si_reset.
si_guard() { # test folder
	( cd -P "$1" && pwd -P ) > "$SI_DIR/control/guard" || { _ko "si_guard: no folder $1"; return 1; }
}

# After every mv, ln and rm: each "_last" in the folder is missing or names a
# complete snapshot.
si_audit() { echo "$1" > "$SI_DIR/control/audit"; } # persist dir

si_log() { [ ! -f "$SI_DIR/control/log.$1" ] || /usr/bin/sed 's/^[^ ]* //' "$SI_DIR/control/log.$1"; } # run

si_reset() {
	local item
	_si_check_folder
	for item in "$SI_DIR"/control/*; do
		case "$item" in */guard) ;; *) [ ! -e "$item" ] || /bin/rm -r "$item" ;; esac
	done
}

# Ends every case.
si_check() { # [label]
	local label="${1:-stand-ins}" control="$SI_DIR/control" item kind good=true
	for item in "nested:nested call" "capped:too many calls" "timeout:gate not released" \
		"refused:refused" "action.failed:action failed" "audit.wrong:wrong last snapshot"; do
		kind="${item%%:*}"
		[ -s "$control/$kind" ] || continue
		good=false
		_ko "$label: ${item#*:}: $(/usr/bin/head -1 "$control/$kind")"
	done
	for item in "$control"/hold.*; do
		[ -d "$item" ] && [ ! -e "$item/reached" ] || continue
		good=false
		[ -e "$item/missed" ] || _ko "$label: gate ${item##*/hold.} not reached"
	done
	[ "$good" = true ] && _ok "$label: every call and gate as planned"
}
