#!/usr/bin/env bash
# A new, unused shell is replaced by the saved session. An older or used one is kept.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- what the result looks like ---
_replaces() { # label [first saved window]
	new_idle fresh
	note_pane fresh "$pane"
	three_pane_snapshot fresh saved "$2"
	restore_run fresh quiet fresh
	assert_removed fresh "$1: the old pane is gone"
	assert_three_panes fresh saved "$1" "$2"
	end_case "$1"
}
replaces_new_shell() {
	_replaces "same first window"
	_replaces "first window 3" 3
	tmuxp set -g base-index 1
	_replaces "base-index 1" 1
	tmuxp set -g base-index 0
	tmuxp set -g default-command ""
	_replaces "no default-command"
	tmuxp set -g default-command "env \"PS1=RDY\" 'X=a  b' HISTFILE= /bin/bash --norc --noprofile"
	_replaces "default-command with quotes and spaces"
}

restore_key() {
	tmuxp new-session -d -s proj -x 80 -y 24
	pane="$(live_panes proj)"
	wait_prompt "$pane"
	note_pane proj "$pane"
	three_pane_snapshot proj saved
	start_client proj
	restore_by_key "the restore key"
	assert_three_panes proj saved "the restore key"
	assert_removed proj "the restore key: the old pane is gone"
	end_client
	end_case "the restore key"
}

# --- how old a new session may be ---
age_limits() {
	local age
	new_idle age0 age59 age60 age-10
	for age in 0 59 60 -10; do
		note_pane "age$age" "$(live_panes "age$age")"
		lone_snapshot "age$age"
	done
	for age in 0 59 60 -10; do
		freeze_aged "age$age" "$age"
		restore_run "age$age" quiet "age$age"
	done
	for age in 0 59; do
		assert_removed "age$age" "$age s old: the old pane is gone"
		assert_started_once "$age s old" "saved_age$age"
	done
	for age in 60 -10; do
		assert_survives "age$age" "$age s old: the pane is kept"
		assert_started "saved_age$age" 0 "$age s old: its saved program is not started"
	done
	end_case "age"
}

# --- programs that a shell runs while it starts ---
# Every new shell runs the script <name>.
shell_with_helper() { # name
	printf 'PS1=RDY\nHISTFILE=\n%s\n' "$WORK/bin/$1" > "$WORK/rc"
	tmuxp set -g default-command "/bin/bash --rcfile $WORK/rc"
}
waits_for_helper() {
	cat > "$WORK/bin/short_helper" <<EOF
#!/bin/bash
[ ! -e "$WORK/helper" ] || exit 0
echo \$\$ > "$WORK/helper"
for ((i = 0; i < 200; i++)); do [ -e "$WORK/helper.end" ] && break; /bin/sleep 0.05; done
EOF
	cat > "$WORK/end_helper" <<EOF
kill -0 "\$(< "$WORK/helper")" && : > "$WORK/helper.seen"
: > "$WORK/helper.end"
EOF
	chmod +x "$WORK/bin/short_helper"
	shell_with_helper short_helper
	tmuxp new-session -d -s starting -x 80 -y 24
	poll_until 10 test -s "$WORK/helper" || _ko "setup: no helper"
	pane="$(live_panes starting)"
	note_pane starting "$pane"
	three_pane_snapshot starting saved
	si_act starting after 'ps *-t *' "$WORK/end_helper" 1
	restore_run starting quiet starting
	assert_file "$WORK/helper.seen" "a helper that ends: the restore looks while it runs"
	assert_removed starting "a helper that ends: the old pane is gone"
	: > "$WORK/helper.end"
	assert_three_panes starting saved "a helper that ends"
	end_case "a helper that ends"
}

helper_that_stays() {
	local session
	cat > "$WORK/bin/long_helper" <<EOF
#!/bin/bash
for ((i = 0; i < 300; i++)); do [ ! -e "$WORK/helpers.end" ] || break; /bin/sleep 0.2; done &
EOF
	chmod +x "$WORK/bin/long_helper"
	shell_with_helper long_helper
	new_idle hook4 hook5 name2
	for session in hook4 hook5 name2; do
		note_pane "$session" "$(live_panes "$session")"
		lone_snapshot "$session"
	done
	freeze_aged hook4 4
	restore_run hook4 _hook "_session_id=$(id_of hook4)" quiet
	assert_removed hook4 "a helper that stays, hook, 4 s old: the old pane is gone"
	assert_started_once "a helper that stays, hook, 4 s old" saved_hook4
	appear_aged hook5 5
	start_restore_run hook5 _hook "_session_id=$(id_of hook5)" quiet
	[ -z "$ONE_BY_ONE" ] || finish_run hook5
	start_restore_run name2 quiet name2
	finish_run hook5
	finish_run name2
	for session in hook5 name2; do
		assert_survives "$session" "a helper that stays: the pane is kept ($session)"
		assert_started "saved_$session" 0 "a helper that stays: its saved program is not started ($session)"
	done
	end_case "a helper that stays"
	: > "$WORK/helpers.end"
}

# --- a shell that is kept in the place of a saved program ---
# The printed steps are followed in test_restore_kept.sh.
kept_shell() {
	local text
	new_idle kept
	note_pane kept "$pane"
	lone_snapshot kept
	appear_aged kept 60
	restore_run kept quiet kept
	text="$(run_errors kept)"
	assert_contains "$text" "kept" "a kept shell: the session is named"
	assert_contains "$text" "prog saved_kept" "a kept shell: its program is named"
	assert_contains "$text" "tmux kill-session" "a kept shell: how to get it back"
	assert_eq "$(state_of kept)" "done" "a kept shell: the state is done"
	assert_survives kept "a kept shell: the pane is kept"
	end_case "a kept shell"

	new_idle kept
	run_program "$pane" live
	note_pane kept "$pane" "$job"
	lone_snapshot kept
	appear_aged kept 60
	restore_run kept quiet kept
	assert_eq "$(run_errors kept)" "" "a running program: no message"
	assert_eq "$(state_of kept)" "done" "a running program: the state is done"
	assert_survives kept "a running program: the pane is kept"
	end_case "a running program"
}

restore_setup
assert_ps_works
run_cases replaces_new_shell restore_key age_limits waits_for_helper helper_that_stays kept_shell
restore_teardown
finish
