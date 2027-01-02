# key bindings
default_save_key="C-s"
save_option="@persist-save"
save_path_option="@persist-save-script-path"

default_restore_key="C-r"
restore_option="@persist-restore"
restore_path_option="@persist-restore-script-path"

# Legacy option names tmux-continuum reads to find a save/restore script to
# invoke - the periodic timer for save, boot-time for restore. Exposed for
# cross-compat; see scripts/continuum_save_compat.sh and
# scripts/continuum_restore_compat.sh for why these aren't just
# save_path_option/restore_path_option again.
continuum_save_path_option="@resurrect-save-script-path"
continuum_restore_path_option="@resurrect-restore-script-path"

# default processes that are restored
default_proc_list_option="@persist-default-processes"
default_proc_list='vi vim view nvim emacs man less more tail top htop irssi weechat mutt claude codex copilot cursor-agent agy gemini opencode'

# User defined processes that are restored
#  'false' - nothing is restored
#  ':all:' - all processes are restored
#
# user defined list of programs that are restored:
#  'my_program foo another_program'
restore_processes_option="@persist-processes"
restore_processes=""

# Defines part of the user variable. Example usage:
#   set -g @persist-strategy-vim "session"
restore_process_strategy_option="@persist-strategy-"

inline_strategy_token="->"
inline_strategy_arguments_token="*"

save_command_strategy_option="@persist-save-command-strategy"
default_save_command_strategy="ps"

# Pane contents capture options.
# Capturing pane contents (visual command history) is enabled by default.
# Each pane's contents are saved to its own file, keyed by session, so panes
# are always restored per session. Set '@persist-capture-pane-contents' to
# 'off' to disable.
# @persist-pane-contents-area option can be:
#   'visible' - capture only the visible pane area
#   'full'    - capture the full pane contents
pane_contents_option="@persist-capture-pane-contents"
default_pane_contents="on"
pane_contents_area_option="@persist-pane-contents-area"
default_pane_contents_area="full"

# set to 'on' to ensure panes are never ever overwritten
overwrite_option="@persist-never-overwrite"

# Hooks are set via ${hook_prefix}${name}, i.e. "@persist-hook-post-save-all"
hook_prefix="@persist-hook-"

# Snapshots older than this many days are erased automatically (on save and on
# server start), except for the latest one of each session.
delete_backup_after_option="@persist-delete-backup-after"
default_delete_backup_after="7" # days

# Keep at most this many snapshots per session (the newest ones). Older extras
# are erased once they are an hour old. 0 means unlimited (only age-based pruning).
max_snapshots_option="@persist-max-snapshots"
default_max_snapshots="0"

# How a snapshot stores its layout and pane contents:
#   'together'  - one file per snapshot, "<session>_<timestamp>.tgz"
#   'separate'  - layout "<session>_<timestamp>.txt" plus a companion
#                 "<session>_<timestamp>_pane_contents.tgz"
# Restore auto-detects the format from the files, so this only affects new saves.
snapshot_format_option="@persist-snapshot-format"
default_snapshot_format="together"

# Skip writing a new snapshot when a session's content (layout + pane contents)
# is byte-identical to its latest snapshot. The existing snapshot's mtime is
# refreshed instead, so age-based pruning keeps it alive without piling up
# duplicate files on every detach. Set to 'off' to always write a new snapshot.
skip_unchanged_option="@persist-skip-unchanged"
default_skip_unchanged="on"

# Automatically save when a client detaches or a session is closed. This covers
# detaching (prefix + d), disconnecting (terminal closed) and exiting a session
# (Ctrl-d out of the last pane). Set to 'off' to disable.
save_on_exit_option="@persist-save-on-exit"
default_save_on_exit="on"

# Automatically restore a session's saved contents when a session with that name
# is created. Set to 'off' to disable.
auto_restore_option="@persist-auto-restore"
default_auto_restore="on"

# Restore all saved sessions when the server starts, while the first client waits. Only on
# a server whose socket is called "default". Set to 'on' to enable.
startup_restore_option="@persist-startup-restore"
default_startup_restore="off"

# Save sessions that have no explicit name. tmux names an unnamed session with a
# number (0, 1, 2, ...), counting from 0 again on each server, so these are
# usually throwaway sessions - but a session can also be deliberately,
# explicitly named something that happens to look numeric (a ticket number, a
# port, a year), and there is no way to tell the two apart with certainty
# (see is_session_unnamed). Saved by default, like any other
# session, so nothing is ever silently dropped out of the box; set to 'off' to
# skip genuinely-unnamed sessions and reduce persist-dir clutter, accepting
# the narrow residual risk that a deliberately-numeric name coincidentally
# matching its own session gets skipped too (a manual save names every session
# it skips).
save_unnamed_option="@persist-save-unnamed"
default_save_unnamed="on"

# Internal options, set by the plugin for each server.
# "1" once the plugin has looked at every session that existed when it was loaded. An
# unset state of a session then means that its hook is still to come.
marks_option="@persist-marks"
# The age limit for "all" and for automatic restores, see restore_cutoff.
restore_cutoff_option="@persist-restore-cutoff"
# "1" while a startup restore is running, "done" once it has ended.
startup_option="@persist-startup"
# The process number of the plugin load that set it to "1".
startup_owner_option="@persist-startup-owner"
# "restoring-<pid>-<epoch>-all" while a "restore.sh all" by hand is running.
restoring_all_option="@persist-restoring-all"
# "1" once the user was told that @persist-startup-restore was turned on too late.
startup_late_option="@persist-startup-late"
