A dependency that is not a module name is refused before its path is
read.
The plan prefers the module whose id is the name, the version and the
recipe toolchain, and then the same id with a version suffix.
The first tier that has a candidate in a source wins.
The installed set is read before the base tree.
A bare installed id beats a toolchain id found only on the base tree.
The bare id is used when no installed id carries the toolchain.
A system or dummy recipe keeps the bare id.
