`eb-local rebind` no longer keeps every file it reads while it plans
`$ORIGIN` run paths.
Each file is read into its own buffer, which is freed once the planned
bytes are copied out.
The plan also frees each directory buffer, and every path it does not
keep, before it returns.
