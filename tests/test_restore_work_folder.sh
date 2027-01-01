#!/usr/bin/env bash
# Each restore unpacks into a work folder of its own. Restores that overlap do not touch
# each other's files, and nothing else in the persist dir.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"

RESTORE="$PLUGIN_DIR/scripts/restore.sh"
fixture_setup

# "prog <id>" logs its start and every line it reads, because a command that is typed
# into a running program starts nothing.
mkdir "$WORK/bin"
cat > "$WORK/bin/prog" <<EOF
#!/bin/bash
echo "\$1 started" >> "$WORK/programs"
while IFS= read -r line; do echo "\$1 read \$line" >> "$WORK/programs"; done
EOF
# A restore deletes its files at its end, and a shell that starts slowly can miss them.
# That is not tested here, so each restore waits until the panes show their texts.
cat > "$WORK/bin/wait-for-texts" <<EOF
#!/bin/bash
for i in {1..60}; do
	all=yes
	for pane in \$("$SI_REAL_tmux" list-panes -a -F '#{session_name}=#{pane_id}'); do
		case "\$pane" in _bootstrap=*) continue ;; esac
		"$SI_REAL_tmux" capture-pane -p -S - -t "\${pane##*=}" | grep -q '^end' || all=""
	done
	[ -z "\$all" ] || exit 0
	sleep 0.05
done
EOF
chmod +x "$WORK/bin/prog" "$WORK/bin/wait-for-texts"
# A pane gets the PATH of the client that creates it, or that of the server.
export PATH="$WORK/bin:$PATH"
tmuxp set-environment -g PATH "$PATH"
tmuxp set -g default-command /bin/sh
tmuxp set -g @persist-processes prog
tmuxp set -g @persist-hook-pre-restore-pane-processes "'$WORK/bin/wait-for-texts'"

# The plugin's own hook. Only one case arms it.
tmuxp set -g @persist-auto-restore on
run load "$PLUGIN_DIR/persist.tmux"
hook="$(tmuxp show-hooks -g session-created | sed -n 's/^session-created\(\[0\]\)* //p')"
tmuxp set-hook -gu session-created
assert_contains "$hook" "restore.sh" "fixture: the plugin installs its hook"

# A snapshot with two panes in the first window and one in the second. Each has a text
# and a program.
saved_session() { # session
	local pane
	: > "$WORK/expected/$1.panes"
	for pane in 0.0 0.1 1.0; do
		printf '%s\tOWN_%s_%s\tprog %s_%s\n' "$pane" "$1" "$pane" "$1" "$pane" >> "$WORK/expected/$1.panes"
	done
	printf '0\tfirst_%s\n1\tsecond_%s\n' "$1" "$1" > "$WORK/expected/$1.windows"
	make_snapshot "$1" 20260101T000000 saved
	point_last "$1" "$made"
}

_programs_run() { [ "$(grep -c "^$1_.* started" "$WORK/programs")" -ge 3 ]; }
assert_restored() { # session label
	local pane texts="" want=""
	assert_eq "$(tmuxp list-panes -s -t "$1:" -F '#{window_index}.#{pane_index} #{window_name}' 2>&1 | tr '\n' '|')" \
		"0.0 first_$1|0.1 first_$1|1.0 second_$1|" "$2: $1 has its windows and names"
	for pane in 0.0 0.1 1.0; do
		texts="$texts$pane $(tmuxp capture-pane -p -S - -t "$1:$pane" 2>/dev/null | grep '^OWN_' | tr '\n' ' ')|"
		want="$want$pane OWN_$1_$pane |"
	done
	assert_eq "$texts" "$want" "$2: $1 has its texts"
	poll_until 3 _programs_run "$1"
	assert_eq "$(grep "^$1_" "$WORK/programs" | LC_ALL=C sort | tr '\n' '|')" \
		"$1_0.0 started|$1_0.1 started|$1_1.0 started|" "$2: $1 has its programs, each once"
}

work_folders() { ( cd "$DIR" && ls -A | grep -E '^(restore$|\.restore\.)' | tr '\n' ' ' ); }
assert_one_folder() { # label
	local folders="$(work_folders)"
	case "$folders" in
		.restore.??????" ") _ok "$1: the held restore has its own work folder" ;;
		*) _ko "$1: the held restore has its own work folder (got '$folders')" ;;
	esac
}
start_case() {
	local session
	for session in $(tmuxp list-sessions -F '#{session_name}' | grep -v '^_bootstrap$'); do
		tmuxp kill-session -t "$session:"
	done
	new_case
	: > "$WORK/programs"
}
end_case() { # label
	assert_eq "$(work_folders)" "" "$1: no work folder is left"
	si_check "$1"
}
hold_second_window() { # run restore-argument...
	local run="$1"; shift
	si_hold "window_$run" "$run" before 'tmux *new-window *'
	start_run "$run" "$RESTORE" "$@"
	held_at "window_$run" || _ko "setup: run $run is held before its second window"
}

# --- by name, next to another by name ---
for format in together separate; do
	label="by name, $format"
	start_case
	use_format "$format"
	saved_session mine
	saved_session other
	hold_second_window A mine quiet
	assert_one_folder "$label"
	run B "$RESTORE" other quiet
	assert_one_folder "$label, after the other restore"
	assert_restored other "$label"
	si_go window_A
	finish_run A
	assert_restored mine "$label"
	end_case "$label"
done
use_format together

# --- "all", next to the plugin's own hook ---
# "all" lists the snapshots before that of "other" exists, so it restores only "mine".
_hook_ended() { [ -s "$WORK/hooked" ]; }
label="all, next to the hook"
start_case
saved_session mine
hold_second_window A all quiet
saved_session other
tmuxp set-hook -g session-created "${hook%\"}; echo ended >> '$WORK/hooked'\""
tmuxp new-session -d -s other -x 80 -y 24
poll_until 20 _hook_ended || _ko "$label: the hook ends"
tmuxp set-hook -gu session-created
assert_one_folder "$label, after the hook"
assert_restored other "$label"
si_go window_A
finish_run A
assert_restored mine "$label"
end_case "$label"

# --- the other way round: "all" ends in the middle of a restore for the hook ---
label="all ends during the hook's restore"
start_case
saved_session other
si_hold session A before 'tmux *new-session *'
start_run A "$RESTORE" all quiet
held_at session || _ko "setup: run A is held before its first session"
saved_session mine
mine_id="$(tmuxp new-session -d -P -F '#{session_id}' -s mine -x 80 -y 24)"
hold_second_window B "_session_id=$mine_id" quiet
si_go session
finish_run A
assert_one_folder "$label"
assert_restored other "$label"
si_go window_B
finish_run B
assert_restored mine "$label"
end_case "$label"

# --- next to the part of "all" that runs when a client attaches ---
label="by name, next to the restore of the focus"
start_case
saved_session mine
saved_session other
hold_second_window A mine quiet
run B "$RESTORE" _deferred_focus_restore quiet
assert_one_folder "$label"
si_go window_A
finish_run A
assert_restored mine "$label"
end_case "$label"

# --- next to a save, which deletes work folders older than an hour ---
# Older versions packed the folder itself, as ".". When GNU tar unpacks that, the work
# folder gets its old time. The tar of macOS leaves the time alone, so this does the same
# there, unless the call names what to unpack or has the option "m" (--touch).
cat > "$WORK/time-of-dot" <<EOF
case "\$1" in --*) ;; *m*) exit 0 ;; esac
for option in "\$@"; do
	case "\$option" in --touch) exit 0 ;; --*) ;; -*m*) exit 0 ;; esac
done
while [ "\$#" -gt 2 ] && [ "\$1" != -C ]; do [ ! -f "\$1" ] || archive="\$1"; shift; done
if [ "\$#" -eq 2 ] && "\$SI_REAL_tar" tzf "\$archive" | /usr/bin/grep -qx '\./'; then
	"\$SI_REAL_touch" -r "$WORK/made" "\$2"
fi
EOF
for entries in . "./layout ./pane_contents"; do
	label="archive of $entries, two hours old, next to a save"
	start_case
	saved_session mine
	touch_seconds_ago 7200 "$WORK/made/pane_contents" "$WORK/made"
	tar czf "$DIR/$made" -C "$WORK/made" $entries
	assert_eq "$(tar tzf "$DIR/$made" | grep -cx '\./')" "$([ "$entries" = . ] && echo 1 || echo 0)" "$label: as an older version or as today"
	si_act A after 'tar x* -C *' "$WORK/time-of-dot"
	hold_second_window A mine quiet
	run B "$SAVE" quiet _bootstrap
	assert_contains "$(last_of _bootstrap)" "_bootstrap_" "$label: the save ran"
	assert_one_folder "$label"
	si_go window_A
	finish_run A
	assert_restored mine "$label"
	end_case "$label"
done

# --- folders that are not the restore's own ---
# A restore that a hook of a save starts can find the save's work folder in its
# environment.
foreign_files() { ( cd "$DIR" && for file in restore/layout restore/pane_contents/text .restore.abcdef/layout "$WORK/foreign/layout"; do echo "$file $(cat "$file" 2>&1)"; done ); }
check_foreign() { # label restore-argument
	local label="$1, folders of others" before
	start_case
	saved_session mine
	mkdir -p "$DIR/restore/pane_contents" "$DIR/.restore.abcdef" "$WORK/foreign"
	echo one > "$DIR/restore/layout"
	echo two > "$DIR/restore/pane_contents/text"
	echo three > "$DIR/.restore.abcdef/layout"
	echo four > "$WORK/foreign/layout"
	before="$(foreign_files)"
	run A env PERSIST_STAGING="$WORK/foreign" "$RESTORE" "$2" quiet
	assert_eq "$(foreign_files)" "$before" "$label: left alone"
	[ "$2" = _deferred_focus_restore ] || assert_restored mine "$label"
	assert_eq "$(work_folders)" ".restore.abcdef restore " "$label: no other folder is left"
	si_check "$label"
}
check_foreign "by name" mine
check_foreign "all" all
check_foreign "the focus" _deferred_focus_restore

fixture_teardown
finish
