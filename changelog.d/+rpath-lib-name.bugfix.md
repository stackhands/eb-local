The file-path arm recorded the parent directory of an existing file matching `/?*/lib*.so` or `/?*/lib*.so.[0-9]*`.
An existing `/opt/lib64/plugin.so` matched, and the wrapper recorded `/opt/lib64`.
When `/opt/lib64` is the earliest DT_RPATH entry, the loader searches it first and can open an older library from it.
An absolute linked file now adds its parent directory only when its name matches `lib*.so` or `lib*.so.[0-9]*`.
`-L`, `--library-path=`, and `LIBRARY_PATH` still record directories, and `libfoo.a` adds nothing.
