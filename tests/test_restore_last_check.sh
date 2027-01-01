#!/usr/bin/env bash
# What may be replaced is checked again right before it is removed: a pane that comes
# into use during its own restore stays.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"
source "$(dirname "$0")/helpers/late_use.sh"

program_started()   { changes_during_restore program "a program is started during the restore" start_program; }
window_opened()     { changes_during_restore window "a window is opened during the restore" open_window; }
minute_passed()     { changes_during_restore minute "the session becomes 60 s old during the restore" age_passes; }
pane_exchanged()    { changes_during_restore exchanged "a new window is opened and the old pane closed" move_to_new_window; }
shell_replaced()    { changes_during_restore shell "the shell is replaced during the restore" replace_shell; }

restore_setup
assert_ps_works
run_cases unchanged program_started window_opened minute_passed pane_exchanged shell_replaced
restore_teardown
finish
