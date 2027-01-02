# Changelog

### v6.0.0, 2027-01-02

- Breaking change: tmux 3.2 or later is now required. On an older tmux nothing is saved
  or restored, and the save and restore keys show a message that says so. Snapshots made
  under older tmux versions still restore.
- Sessions with no explicit name can now be skipped on save, opt-in, to avoid
  littering the persist dir with `8_last`-style snapshots for tmux's own
  auto-numbered throwaway sessions (`set -g @persist-save-unnamed 'off'`).
  Saved normally by default: a session's numeric name doesn't always mean
  tmux auto-assigned it (a deliberately-named ticket number, port, or year
  looks the same), so nothing is ever silently dropped out of the box.
  Detection compares the name against the session's own internal id (tmux's
  actual auto-naming formula), and a manual save names the sessions it skips.
- Fixes agent CLI session restore for absolute-path launches. When a PATH
  wrapper `exec`s the real binary (e.g. `/usr/bin/claude` →
  `/opt/claude-code/bin/claude`), the save strategy records the absolute path;
  restore matching and strategy lookup now fall back to the executable's
  basename, so `claude` (and the other agents) is relaunched and resumed
  instead of left as a bare shell. Bare launches are unaffected.
- Security: part of a saved command could run as a shell command on restore, e.g.
  `cmd` in `tail -f 'x;cmd'`. Every word of a saved command is now quoted, and only
  the text you write after `->` in `@persist-processes` is typed as it is. Commands
  that can't be typed safely, such as ones with a newline or a tab, are no longer
  restored. See [how a saved command is typed](docs/restoring_programs.md#typed).
- Security: `#(cmd)` in the name of a directory, window or program, or in a pane
  title, could run on restore, and so could a tmux command in a damaged snapshot.
- Session names, window names, pane titles and directories with a `#`, a backslash,
  a `;` at the end or a `-` at the start are now restored exactly. Before, the name
  changed or the pane opened in your home directory.
- Grouped sessions are saved with the oldest one as the original, also when their
  tmux ids have a different number of digits. Before, panes could be lost.
- The `pgrep` save strategy saves the arguments of a command on Linux too. Before,
  only its name was saved.
- An inline strategy can have text after `*`, as in `"ssh->autossh * && date"`.
  Before, the `*` was replaced by file names.
- Security: with auto-restore on (the default), a session's name could run as a
  shell command when the session was created or restored. Names are now only ever
  treated as data, and sessions named `all` or `quiet`, or with spaces in the
  name, are auto-restored correctly. Reload your tmux config or restart tmux after updating: a
  running server keeps the old hook until then.
- Snapshots are now readable only by you, whatever your umask is. Snapshots
  written by older versions become private on the next save or plugin load. The
  persist dir itself is set to `0700` when the plugin creates it or it is the
  default one; an existing folder set with `@persist-dir` keeps its permissions.
- An interrupted save no longer replaces a session's good snapshot. When the tmux
  server shuts down (or the session closes) while a session is being saved, the
  incomplete save is dropped and the previous snapshot stays, however old it is.
  Old snapshots are also kept if tmux can't be asked for the retention settings,
  and by a save that saved nothing. Restore skips a missing or 0-byte snapshot
  instead of failing, which could close an auto-restored session immediately.
- Saves that overlap no longer damage each other. Before, two saves at the same time,
  or one started right after another was killed, could store the panes of one session
  under the name of another. Each save now works in its own hidden folder, and a
  snapshot appears under its final name only when it is complete.
- Restores that overlap no longer take each other's pane contents or windows. Each
  restore now works in its own hidden folder instead of `restore/` in the persist dir.
- A restore no longer closes a pane that is in use. Only the single pane of a new session
  is replaced, and only if nothing but a shell runs in it. See
  [what a restore replaces](docs/auto_save_and_restore.md#what-a-restore-replaces).
- Auto-restore restores a session only once, and two restores that start together no longer
  both restore it. Before, programs could be started twice or not at all. Restoring a
  session again by hand adds the window and pane numbers that are missing by then. If
  others have moved up to a closed one's number, that can add a second copy of one of them.
- Restored panes show their saved text also if the shell starts slowly.
- Windows that were there before a restore keep their name, zoom and layout, and attached
  clients stay in their session.
- After an interrupted restore, restoring the session again adds what is missing and names
  the programs that may not have been started.
- A restore reports what went wrong: a damaged snapshot, missing panes, programs that were
  not started and sessions that were skipped. Scripts find it on stderr.
- If `@persist-processes` gives several commands for one program, and together they are too
  long for the terminal (1023 bytes, 4095 on Linux), none of them is typed, and a message
  names the program. Before, part of them could be lost. A shell without a line editor, such
  as `dash`, still gets them, after up to 10 seconds, if none of them alone is too long.
- Turning auto-restore on in a running server no longer replaces panes of sessions that
  are older than a minute.
- A session whose name continues like a snapshot file of another one, such as
  `work_20260101T000000.x` next to `work`, no longer has its snapshots erased with those
  of the other. Old snapshots of sessions whose name starts with a dot are now erased
  like all others.
- A snapshot is never overwritten. Saving a session twice within a second now makes two
  snapshots, which can take up to a second longer.
- The latest snapshot of a session is never erased, however old it is. Before, a
  closed session disappeared after 8 days. Older snapshots still follow
  `@persist-delete-backup-after`.
- With `@persist-max-snapshots` set, snapshots less than an hour old are kept until a
  later save, so there can be more than the limit for a while.
- A save no longer deletes output together with the prompt, such as the lines of `seq 3`,
  or the last line of a program that is still running. Only the line of the cursor goes,
  and the upper lines of a longer prompt once a restore has shown that they are part of
  it. One copy of those lines can stay for each restore after which you ran something.
  Prompts that piled up before 5.1.0 no longer disappear, but don't get more.
- If the latest snapshot is missing or damaged, saving recovers from it. A
  `<session>_last` link that names a missing file is pointed at the newest complete
  snapshot, and a damaged snapshot no longer makes the next save skip the session as
  unchanged.
- If a restore was interrupted, automatic saves leave that session alone, so they can't
  replace its snapshot with a half-restored one. A message says so. Saving resumes when
  you save the session with the save key, or when you restore it again and that completes
  the restore.
- Automatic saves skip a session while it is being restored and for a minute after that.
  A save with the key during a restore says that the session was not saved and why.
- Automatic saves skip a new session that has a snapshot for its first minute if
  auto-restore is on, so that they can't save it before it is restored.
- An automatic save that fails writes the session's name to stderr.
- A manual save that could not save a session now names it instead of showing
  "Tmux environment saved!". That includes a snapshot that could not be written
  completely and a `post-save-layout` hook that calls `exit`.
- A save that can't write down all panes and windows, such as on a full disk, now fails and
  the previous snapshot stays. So does the save of a grouped session if tmux doesn't say
  which window was the last one.
- The plugin also works from a folder with a space in its path. Before, nothing was saved
  or restored, and nothing said so.
- The `ps` and `pgrep` save strategies save the program in the foreground, also if the
  shell started another one in the background before. BusyBox can't tell which one that
  is: there, `ps` still saves the first, and `pgrep` saves none if there are several.
- The `ps` save strategy only asks about the pane's own terminal. That makes saving faster
  where `ps` is slow to list everything.
- A pane without a title, with an ended program, or with a program whose name has a newline
  or a tab is saved with its own values. Before, they could be mixed up, and the command
  of an unrelated process could be saved for the pane.
- Sessions whose name starts with `-` can now be restored. Before, their
  snapshots were written but never found again.
- Sessions named with a number that is also a window of the current session are now
  saved with their own panes.
- Sessions with a `:` in their name, or with a `$` or `=` at the start, can now be
  saved. A session called `-n` is saved under its own name. Before, its files had none.
- `save.sh <name>` only saves the session with exactly this name. Before, `save.sh fo`
  could store the panes of `foo` under the name `fo`. If there is no such session,
  nothing is saved, and a manual save shows `no session named <name>`.
- `save.sh` and `restore.sh` accept `--` before a session name. What follows is always
  a name: `save.sh quiet -- all` saves only the session called `all`.
- A session that is renamed while it is being saved is saved under its new name. Before,
  it was not saved at that moment.
- Saves no longer need a UTF-8 locale, e.g. when a scheduled job runs `save.sh`. Before,
  nothing was saved without one. Commands with letters like `é` are then saved correctly
  on macOS too, if `C.UTF-8` or `en_US.UTF-8` is installed.
- The [snippets that save when a shell exits](docs/auto_save_and_restore.md) now save
  the shell's own session, also when your terminal shows another one or none is
  attached. Copy them again to get this: the old ones work as before, except in a
  session called `--`, which they no longer save.
- Added `scripts/restore.sh all`, which restores every saved session in one pass,
  e.g. after losing the whole tmux server. A session that comes back with panes
  missing, because the old server was still shutting down, is retried; sessions
  that still don't match their snapshot are reported. See
  [restoring everything at once](docs/restoring_previously_saved_environment.md).
- While `restore.sh all` runs, automatic saves leave the sessions alone that it still has to
  restore. Before, opening one of them then could replace its snapshot with an empty session.
- Added `@persist-startup-restore`. Set to `on`, it restores every saved session when the
  tmux server starts, and the first terminal waits for that, for at most 60 seconds. Off
  by default. See
  [restore everything when tmux starts](docs/auto_save_and_restore.md#restore-everything-when-tmux-starts).
- Loading the plugin no longer blocks tmux for more than 60 seconds. Before, tmux could
  hang for good if the first terminal was closed while the config was loading.
- `restore.sh all` also restores which window and pane of each session were active.
- `restore.sh all` skips sessions that were last saved more than
  `@persist-delete-backup-after` days before the most recently saved one, and names them.
  Auto-restore does the same for sessions whose name is only a number.
- Grouped sessions are restored with their original first, whatever their names.
- [tmux-continuum](docs/continuum_compat.md) now works with no configuration: its
  periodic save saves every session, and its boot-time restore restores every
  saved session. For this the plugin sets `@resurrect-save-script-path` and
  `@resurrect-restore-script-path`, replacing any values they had.
- Sessions with a `/` in their name can now be saved and restored. Before, no
  snapshot was written for them.
- Restored zsh panes are now login shells, like bash ones, so `~/.zprofile` and
  `~/.zlogin` are sourced. The session's own `default-shell` is used when it has
  one: a session set to another shell (e.g. dash) while the global one was bash
  used to close on restore.
- Pane working directories with consecutive spaces in their path are now restored
  correctly.
- Restore skips snapshot lines that have no session name (possible with old tmux
  versions) instead of printing errors; the valid sessions still restore.
- Removed personal AI coding tool settings (`.claude/`, `.codex/`, `.copilot/`)
  and skill libraries (`.agents/`) from the repository. The plugin never used them.

### v5.1.2, 2026-06-22

- Extends AI agent CLI session restore to five more agents, all on by default:
  GitHub Copilot CLI (`copilot --continue`), Cursor (`cursor-agent --continue`),
  Antigravity (`agy --continue`), Gemini CLI (`gemini --resume`) and `opencode`
  (`opencode --continue`). Each rewrites a bare launch into the CLI's own
  resume-most-recent form and preserves an explicit by-id resume. See
  [restoring AI agent CLI sessions](docs/restoring_agent_sessions.md).

### v5.1.1, 2026-06-22

- Restores AI agent CLI sessions. `claude` and `codex` panes now resume their
  most recent conversation on restore (`claude --continue`, `codex resume
  --last`) instead of launching empty; an explicit `--resume`/`-r` (claude) or
  `resume`/`fork` (codex) you already typed is preserved. Both are in the default
  process list, so it works with no configuration. See
  [restoring AI agent CLI sessions](docs/restoring_agent_sessions.md). Adapted
  from upstream tmux-resurrect [#558](https://github.com/tmux-plugins/tmux-resurrect/pull/558);
  see [`docs/upstream-pr-review.md`](docs/upstream-pr-review.md) for the
  comparison against [#571](https://github.com/tmux-plugins/tmux-resurrect/pull/571)
  and [#572](https://github.com/tmux-plugins/tmux-resurrect/pull/572).

- Saves whose content is byte-identical to a session's latest snapshot no longer
  write a duplicate file; the existing snapshot's mtime is refreshed instead so
  age-based pruning keeps it alive. This keeps auto-save-on-detach from piling up
  identical snapshots. Toggle with `@persist-skip-unchanged` (default `on`).

### v5.1.0, 2026-06-20

- Restored panes no longer pile up duplicate shell prompts. The trailing prompt is
  stripped from saved pane contents, and snapshots already bloated by earlier
  versions clean themselves up on the next save. Works with any prompt, keeps your
  commands and their output, and applies whether you detach or exit with
  `Ctrl-d`.

### v5.0.0, 2026-06-20

First release of the `tmux-persist` fork. Upgrading from tmux-resurrect needs no
changes: existing config keeps working and saved data is migrated automatically.

- Automatically migrates a tmux-resurrect global snapshot
  (`tmux_resurrect_<ts>.txt` + shared `pane_contents.tar.gz`) into per-session
  tmux-persist snapshots on first load. Runs once, never overwrites an existing
  persist snapshot.
- Backward compatible with tmux-resurrect config: any unset `@persist-*` option
  falls back to its old `@resurrect-*` name, and the legacy `~/.tmux/resurrect`
  (or `$XDG_DATA_HOME/tmux/resurrect`) directory is used if no persist dir
  exists. Old options still work but are deprecated (a one-time notice advises
  renaming them).
- CI moved from Travis to GitHub Actions; the test suite runs on every pull
  request (and on demand via workflow_dispatch).
- Disabling `@persist-save-on-exit` / `@persist-auto-restore` now removes the
  corresponding tmux hooks (previously toggling off left them active until the
  server restarted).
- Replaced the old tmux-test/expect tests with a self-contained suite
  (`./tests/run.sh`) covering per-session save/restore, capture-by-default,
  save-all, auto-restore on creation, age/cap/expiry/collision pruning, and the
  together/separate snapshot formats. Dropped the `tmux-test` submodule.
- Pane contents are now stored **inside each snapshot** instead of one shared
  per-session archive, so historical snapshots keep their own contents. New
  `@persist-snapshot-format` chooses how: `together` (default; one
  `<session>_<timestamp>.tgz`) or `separate` (a `.txt` layout plus a
  `_pane_contents.tgz` companion). Restore auto-detects the format.
- Added `@persist-max-snapshots` to cap how many snapshots each session keeps
  (newest kept; default `0` = unlimited). Composes with age-based pruning.
- Snapshot retention is now purely age-based: snapshots older than
  `@persist-delete-backup-after` days (default **7**, was 30 with a 5-copy
  floor) are erased automatically on save and on server start. When all of a
  session's snapshots expire, its `last` pointer and pane-contents archive are
  removed too. Pruning is collision-safe (`a` never affects `a_b`).
- Renamed the project to `tmux-persist`; tmux options are now `@persist-*` and
  the default save directory is `~/.tmux/persist` (or
  `$XDG_DATA_HOME/tmux/persist`).
- Pane-contents capture is now **enabled by default** (set
  `@persist-capture-pane-contents 'off'` to disable).
- **Auto-save on exit.** Sessions are saved automatically on the
  `client-detached` and `session-closed` tmux hooks (covers detaching,
  disconnecting and exiting). Disable with `@persist-save-on-exit 'off'`.
- **Per-session save and restore.** Each session is now saved to its own files
  named `<session>_*` (`<session>_<timestamp>.txt`, `<session>_last`,
  `<session>_pane_contents.tar.gz`) instead of one shared `last` /
  `tmux_resurrect_*.txt` / `pane_contents.tar.gz`. Restore acts on the session
  you are attached to (or a session name passed to `restore.sh`) and no longer
  recreates or switches to other sessions — fixing the bug where restoring one
  session pulled in another's panes/contents.

### v4.0.0, 2022-04-10
- Proper handling of `automatic-rename` window option.
- save and restore tmux pane title (breaking change: you have to re-save to be
  able to properly restore!)

### v3.0.0, 2021-08-30
- save and restore tmux pane contents (@laomaiweng)
- update tmux-test to solve issue with recursing git submodules in that project
- set options quietly in `persist.tmux` script
- improve pane contents restoration: `cat <file>` is no longer shown in pane
  content history
- refactoring: drop dependency on `paste` command
- bugfix for pane contents restoration
- expand tilde char `~` if used with `@persist-dir`
- do not save empty trailing lines when pane content is saved
- do not save pane contents if pane is empty (only for 'save pane contents'
  feature)
- "save pane contents" feature saves files to a separate directory
- archive and compress pane contents file
- make archive & compress pane contents process more portable
- `mutt` added to the list of automatically restored programs
- added guide for migrating from tmuxinator
- fixed a bug for restoring commands on tmux 2.5 (and probably tmux 2.4)
- do not create another persist file if there are no changes (credit @vburdo)
- allow using '$HOSTNAME' in @persist-dir
- add zsh history saving and restoring
- delete persist files older than 30 days, but keep at least 5 files
- add save and restore hooks
- always use `-ao` flags for `ps` command to detect commands
- Deprecate restoring shell history feature.
- `view` added to the list of automatically restored programs
- Enable vim session strategy to work with custom session files,
  e.g. `vim -S Session1.vim`.
- Enable restoring command arguments for inline strategies with `*` character.
- Kill session "0" if it wasn't restored.
- Add `@persist-delete-backup-after` option to specify how many days of
  backups to keep - default is 30.

### v2.4.0, 2015-02-23
- add "tmux-test"
- add test for "persist save" feature
- add test for "persist restore" feature
- make the tests work and pass on travis
- add travis badge to the readme

### v2.3.0, 2015-02-12
- Improve fetching proper window_layout for zoomed windows. In order to fetch
  proper value, window has to get unzoomed. This is now done faster so that
  "unzoom,fetch value,zoom" cycle is almost unnoticable to the user.

### v2.2.0, 2015-02-12
- bugfix: zoomed windows related regression
- export save and restore script paths so that 'tmux-persist-save' plugin can
  use them
- enable "quiet" saving (used by 'tmux-persist-save' plugin)

### v2.1.0, 2015-02-12
- if restore is started when there's only **1 pane in the whole tmux server**,
  assume the users wants the "full restore" and overrwrite that pane.

### v2.0.0, 2015-02-10
- add link to the wiki page for "first pane/window issue" to the README as well
  as other tweaks
- save and restore grouped sessions (used with multi-monitor workflow)
- save and restore active and alternate windows in grouped sessions
- if there are no grouped sessions, do not output empty line to "last" file
- restore active and alternate windows only if they are present in the "last" file
- refactoring: prefer using variable with tab character
- remove deprecated `M-s` and `M-r` key bindings (breaking change)

### v1.5.0, 2014-11-09
- add support for restoring neovim sessions

### v1.4.0, 2014-10-25
- plugin now uses strategies when fetching pane full command. Implemented
  'default' strategy.
- save command strategy: 'pgrep'. It's here only if fallback is needed.
- save command strategy: 'gdb'
- rename default strategy name to 'ps'
- create `expect` script that can fully restore tmux environment
- fix default save command strategy `ps` command flags. Flags are different for
  FreeBSD.
- add bash history saving and restoring (@rburny)
- preserving layout of zoomed windows across restores (@Azrael3000)

### v1.3.0, 2014-09-20
- remove dependency on `pgrep` command. Use `ps` for fetching process names.

### v1.2.1, 2014-09-02
- tweak 'new_pane' creation strategy to fix #36
- when running multiple tmux server and for a large number of panes (120 +) when
  doing a restore, some panes might not be created. When that is the case also
  don't restore programs for those panes.

### v1.2.0, 2014-09-01
- new feature: inline strategies when restoring a program

### v1.1.0, 2014-08-31
- bugfix: sourcing `variables.sh` file in save script
- add `Ctrl` key mappings, deprecate `Alt` keys mappings.

### v1.0.0, 2014-08-30
- show spinner during the save process
- add screencast script
- make default program running list even more conservative

### v0.4.0, 2014-08-29
- change plugin name to `tmux-persist`. Change all the variable names.

### v0.3.0, 2014-08-29
- bugfix: when top is running the pane `$PWD` can't be saved. This was causing
  issues during the restore and is now fixed.
- restoring sessions multiple times messes up the whole environment - new panes
  are all around. This is now fixed - pane restorations are now idempotent.
- if pane exists from before session restore - do not restore the process within
  it. This makes the restoration process even more idempotent.
- more panes within a window can now be restored
- restore window zoom state

### v0.2.0, 2014-08-29
- bugfix: with vim 'session' strategy, if the session file does not exist - make
  sure vim does not contain `-S` flag
- enable restoring programs with arguments (e.g. "rails console") and also
  processes that contain program name
- improve `irb` restore strategy

### v0.1.0, 2014-08-28
- refactor checking if saved tmux session exists
- spinner while tmux sessions are restored

### v0.0.5, 2014-08-28
- restore pane processes
- user option for disabling pane process restoring
- enable whitelisting processes that will be restored
- expand readme with configuration options
- enable command strategies; enable restoring vim sessions
- update readme: explain restoring vim sessions

### v0.0.4, 2014-08-26
- restore pane layout for each window
- bugfix: correct pane ordering in a window

### v0.0.3, 2014-08-26
- save and restore current and alternate session
- fix a bug with non-existing window names
- restore active pane for each window that has multiple panes
- restore active and alternate window for each session

### v0.0.2, 2014-08-26
- saving a new session does not remove the previous one
- make the directory where sessions are stored configurable
- support only Tmux v1.9 or greater
- display a nice error message if saved session file does not exist
- added README

### v0.0.1, 2014-08-26
- started a project
- basic saving and restoring works
