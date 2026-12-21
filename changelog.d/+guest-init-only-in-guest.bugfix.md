The guest init changes nothing until the kernel command line is the
one eb-local starts its guest with; anywhere else it exits with status
125.
Before, any run as process 1, such as a container entry point, and any
run with `__vm-init` as its first argument mounted over `/tmp` and
`/run` and then tried to power the machine off.
