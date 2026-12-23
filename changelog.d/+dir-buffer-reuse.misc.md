Module walks reuse one directory buffer.
`list` and `uninstall` read module trees with that buffer.
`clean` and `check` read their trees with one buffer.
`rebind` plans a tree with one buffer.
A `--cpu-target` build records installs with one buffer.
Each dirent name is copied before the buffer lists the next directory.
