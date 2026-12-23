`eb-local closure import` and `eb-local closure promote` with `--force` exchange an installed software directory.
The exchange leaves the contents and the mode of each directory unchanged.
A mode of 0555 stays 0555.
A `.swap-generation` file stays out of both directories.
The build uses zig-common 0.22.7.
