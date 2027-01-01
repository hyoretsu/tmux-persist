#!/usr/bin/env bash
# The functions that turn a session name into an id and back. Everything else
# targets sessions through them, so they must never answer with another session.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/session_fixture.sh"

setup
tmuxp set -g @persist-save-on-exit off
new_decoy

write_call_program
call() { # function [args...]
	rm -f "$RUN_DIR/result"
	{
		printf '%s\n' "$RUN_SETUP"
		printf '%q ' bash "$RUN_DIR/call.sh" "$@"
		printf '>%q 2>&1\n' "$RUN_DIR/output"
	} > "$RUN_DIR/run"
	tmuxp run-shell "bash '$RUN_DIR/run'"
	cat "$RUN_DIR/result"
}
new_id() { tmuxp new-session -d -P -F '#{session_id}' -s "$1" cat 2>/dev/null; }

# --- a name, as tmux reports it, gives the id of that session ---
check_batch() { # names...
	local wanted id name ids=()
	for wanted in "$@"; do
		id="$(new_id "$wanted")"
		[ -n "$id" ] && ids+=("$id") || _ko "session '$wanted' is created"
	done
	for id in "${ids[@]}"; do
		name="$(name_of "$id")"
		name_decoy_window "$name"
		assert_eq "$(call session_id_by_name "$name")" "$id|0" "id of '$name'"
	done
	for id in "${ids[@]}"; do tmuxp kill-session -t "$id:"; done
}
check_batch 1 edit foobar foo a.b '$x' =x +1
check_batch -x -n 'my proj' 'back\slash' '{last}' @at %pc a:b

# --- anything but the exact name gives nothing ---
foo="$(new_id foo)"
new_id foobar > /dev/null
name_decoy_window somewindow
for name in fo 'fo*' foo: =foo "$foo" somewindow ''; do
	assert_eq "$(call session_id_by_name "$name")" "|1" "no session is called '$name'"
done

# --- an id gives the current name ---
assert_eq "$(call session_name_by_id "$foo")" "foo|0" "name of an id"
tmuxp rename-session -t "$foo:" renamed
assert_eq "$(call session_name_by_id "$foo")" "renamed|0" "name of an id after a rename"
assert_eq "$(call session_name_by_id '$9999')" "|1" "name of an id that never existed"
tmuxp kill-session -t "$foo:"
assert_eq "$(call session_name_by_id "$foo")" "|1" "name of the id of a closed session"

# --- a list of sessions is not trusted: a stand-in for tmux adds forged lines to it ---
victim="$(new_id victim)"
mkdir "$RUN_DIR/bin"
cat > "$RUN_DIR/bin/tmux" <<EOF2
#!/bin/bash
[ -z "\$SI_ACTIVE" ] || { echo "recursion \$*" >> "$RUN_DIR/log"; exit 97; }
export SI_ACTIVE=1
args=("\$@")
[ "\$1" = -u ] && shift
if [ "\$1" = list-sessions ]; then
	echo forged >> "$RUN_DIR/log"
	printf '%s\n' '$victim:foo' '$victim foo' '$victim	foo' 'foo:$victim'
fi
exec "$TEST_TMUX" "\${args[@]}"
EOF2
chmod +x "$RUN_DIR/bin/tmux"
: > "$RUN_DIR/log"
printf -v RUN_SETUP 'export PATH=%q:$PATH' "$RUN_DIR/bin"
foo="$(new_id foo)"
result="$(call session_id_by_name foo)"
case "$result" in
	"$foo|0"|"|1") _ok "list with forged lines: finds the real session or nothing" ;;
	*) _ko "list with forged lines: finds the real session or nothing (got '$result', the real one is $foo, the other $victim)" ;;
esac
tmuxp kill-session -t "$foo:"
assert_eq "$(call session_id_by_name foo)" "|1" "list with forged lines: finds nothing without the real session"
RUN_SETUP=""
assert_contains "$(cat "$RUN_DIR/log")" "forged" "list with forged lines: was read"
assert_not_contains "$(cat "$RUN_DIR/log")" "recursion" "list with forged lines: the stand-in was not nested"

# --- names in files ---
check_encoding() { # name encoded
	assert_eq "$(call _sanitize_session_for_path "$1")" "$2|0" "file name of '$1'"
	assert_eq "$(call _unsanitize_session_from_path "$2")" "$1|0" "session of the file name '$2'"
}
check_encoding -n -n
check_encoding -e -e
check_encoding -E -E
check_encoding -nE -nE
check_encoding a/b a%2Fb
check_encoding a%2Fb a%252Fb
check_encoding 100% 100%25
check_encoding 'my  proj' 'my  proj'
check_encoding 'back\slash' 'back\slash'
check_encoding 'a\tb' 'a\tb'
check_encoding -- --
check_encoding -x -x

# --- whether a message reached a client ---
detach_clients
assert_eq "$(call display_message "nobody reads this")" "|1" "message without a client: reported as not shown"
attach_control_client zdecoy
assert_eq "$(call display_message "somebody reads this")" "|0" "message with a client: reported as shown"
poll_until 5 shown "somebody reads this" > /dev/null && _ok "message with a client: the client gets it" || _ko "message with a client: the client gets it"

detach_clients
teardown
remove_test_folder "$RUN_DIR"
finish
