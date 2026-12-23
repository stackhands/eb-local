`dev --lock` gives its temporary name a twelve-digit hexadecimal suffix.
The workspace-root registry uses the same length.
`lmod-cache` uses that length for a timestamp.
A restored cache file uses that length too.
A value with zero high bits stays as long as any other value.
`doctor --workspace` gives its probe a sixteen-digit hexadecimal suffix.
