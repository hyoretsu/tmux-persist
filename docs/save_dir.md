# Persist save dir

By default Tmux environment is saved to a file in `~/.tmux/persist` dir.
Change this with:

    set -g @persist-dir '/some/path'

Using environment variables or shell interpolation in this option is not
allowed as the string is used literally. So the following won't do what is
expected:

    set -g @persist-dir '/path/$MY_VAR/$(some_executable)'

Only the following variables and special chars are allowed:
`$HOME`, `$HOSTNAME`, and `~`.

Snapshots that tmux-persist writes are readable by your user only. The folder
itself is made private (`0700`) if the plugin creates it or it is the default
one, but the permissions of an existing folder set with `@persist-dir` are never
changed.

`<session>_last` in this folder is a link to the session's latest snapshot. That
snapshot is never erased automatically. To forget a closed session, delete its
files yourself. If the snapshot that the link names is missing, the next
save or plugin load points the link at the newest complete one.

Hidden folders called `.save.*` and `.restore.*` are work folders. They disappear when
the save or restore is done. If it was killed, a later save removes its folder after an
hour.
