The musl CPU checks keep an objdump or readelf result only when that tool reads the object.
When the tool cannot read the object, the test names the tool error and those checks stop.
An x86_64 objdump still rejects movss, and it rejects cmov on i386 and i586.
The shim test skips when its `unshare -r -m` probe fails.
Synthetic objects for `check --static` carry this node's ELF machine.
