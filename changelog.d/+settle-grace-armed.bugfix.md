`eb-local` gives a reparented descendant the full 500 ms to exit after it starts waiting on `SIGCHLD`.
The check before that wait leaves the full deadline in place.
A descendant that exits during the check is reaped before eb-local reads the logs.
