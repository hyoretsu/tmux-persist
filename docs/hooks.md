# Save & Restore Hooks

Hooks allow to set custom commands that will be executed during session save
and restore. Most hooks are called with zero arguments, unless explicitly
stated otherwise.

Currently the following hooks are supported:

- `@persist-hook-post-save-layout`

  Called after all sessions, panes and windows have been saved.

  Passed single argument of the state file. If the hook calls `exit`, the session
  is not saved and its previous snapshot stays. Can run up to three times for one save
  of a session, each time with a new file: if the session or its latest snapshot changes
  during the save, the save starts over.

- `@persist-hook-post-save-all`

  Called at end of save process right before the spinner is turned off.

- `@persist-hook-pre-restore-all`

  Called at the start of the restore of a session, so once per saved session when
  restoring `all`. It also runs if nothing is missing in the session, but not if the
  session is skipped or its snapshot is damaged. A session that the restore creates
  exists by then, with its first pane.

- `@persist-hook-pre-restore-pane-processes`

  Called before running processes are restored.

- `@persist-hook-post-restore-all`

  Called at end of restore process, once per session (so once per saved
  session when restoring `all`, not once total). It runs for the same sessions as
  `@persist-hook-pre-restore-all`.

### tmux's own hooks

A tmux hook that runs when something is read, such as `after-show-options`,
`after-display-message` or `after-list-panes`, must not print anything with
`display-message -p` or `run-shell`. The plugin would take that text for the answer from
tmux, and could then restore nothing or save to another folder.

### Examples

Here is an example how to save and restore window geometry for most terminals in X11.
Add this to `.tmux.conf`:

    set -g @persist-hook-post-save-all 'eval $(xdotool getwindowgeometry --shell $WINDOWID); echo 0,$X,$Y,$WIDTH,$HEIGHT > $HOME/.tmux/persist/geometry'
    set -g @persist-hook-pre-restore-all 'wmctrl -i -r $WINDOWID -e $(cat $HOME/.tmux/persist/geometry)'
