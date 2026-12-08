The Zig unit job installs virtiofsd.
The job fails when the unit log says virtiofsd is not installed.
The interpreter test reads PT_INTERP from virtiofsd.
It copies that loader to a path of the same length under /opt.
On aarch64 that loader is /lib/ld-linux-aarch64.so.1.
