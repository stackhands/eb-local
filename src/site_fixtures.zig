//! Source files the site tools write for their builds.
//! Each fixture holds the bytes a shell here-document writes, including the newline after its last line.

const std = @import("std");
const common = @import("zig_common");
const sys = common.sys;
const fsx = common.fsx;
const launcher = @import("launcher.zig");
const site = @import("site.zig");
const testscratch = @import("testscratch.zig");
const Site = site.Site;
const Allocator = std.mem.Allocator;

/// The text of dev gslj0.
pub const dev_gslj0 =
    \\#define PY_SSIZE_T_CLEAN
    \\#include <Python.h>
    \\#include <gsl/gsl_sf_bessel.h>
    \\static PyObject *j0(PyObject *self, PyObject *args) {
    \\    double x;
    \\    (void)self;
    \\    if (!PyArg_ParseTuple(args, "d", &x)) return NULL;
    \\    return PyFloat_FromDouble(gsl_sf_bessel_J0(x));
    \\}
    \\static PyMethodDef methods[] = {
    \\    {"j0", j0, METH_VARARGS, NULL},
    \\    {NULL, NULL, 0, NULL},
    \\};
    \\static struct PyModuleDef moduledef = {
    \\    PyModuleDef_HEAD_INIT, "gslj0", NULL, -1, methods,
    \\};
    \\PyMODINIT_FUNC PyInit_gslj0(void) { return PyModule_Create(&moduledef); }
++ "\n";

/// The text of dev fft.
pub const dev_fft =
    \\#include <fftw3.h>
    \\#include <omp.h>
    \\#include <stdio.h>
    \\int main(void) {
    \\    int n = 8; double in[8]; fftw_complex out[5];
    \\    for (int i = 0; i < n; i++) in[i] = i;
    \\    fftw_plan p = fftw_plan_dft_r2c_1d(n, in, out, FFTW_ESTIMATE);
    \\    fftw_execute(p);
    \\    printf("dc=%g threads=%d\n", out[0][0], omp_get_max_threads());
    \\    fftw_destroy_plan(p);
    \\    return out[0][0] == 28.0 ? 0 : 1;
    \\}
++ "\n";

/// The text of dev mpi.
pub const dev_mpi =
    \\#include <mpi.h>
    \\#include <stdio.h>
    \\int main(int c, char **v) { int r; MPI_Init(&c, &v); MPI_Comm_rank(MPI_COMM_WORLD, &r); printf("rank %d\n", r); MPI_Finalize(); return 0; }
++ "\n";

/// The text of dev cmake gsl.
pub const dev_cmake_gsl =
    \\cmake_minimum_required(VERSION 3.20)
    \\project(bessel C)
    \\find_package(GSL REQUIRED)
    \\add_executable(bessel bessel.c)
    \\target_link_libraries(bessel GSL::gsl)
    \\install(TARGETS bessel)
++ "\n";

/// The text of dev bessel.
pub const dev_bessel =
    \\#include <gsl/gsl_sf_bessel.h>
    \\#include <stdio.h>
    \\int main(void) { double y = gsl_sf_bessel_J0(5.0); printf("J0(5) = %.6f\n", y); return y < -0.17 && y > -0.18 ? 0 : 1; }
++ "\n";

/// The text of dev setup.
pub const dev_setup =
    \\from setuptools import setup, Extension
    \\setup(
    \\    name="gslj0",
    \\    version="0.0.1",
    \\    ext_modules=[Extension("gslj0", ["gslj0.c"], libraries=["gsl", "gslcblas"])],
    \\)
++ "\n";

/// The text of dev meson pyproject.
pub const dev_meson_pyproject =
    \\[build-system]
    \\requires = ["meson-python"]
    \\build-backend = "mesonpy"
    \\
    \\[project]
    \\name = "gslj0"
    \\version = "0.0.1"
++ "\n";

/// The text of dev meson build.
pub const dev_meson_build =
    \\project('gslj0', 'c')
    \\py = import('python').find_installation()
    \\rpath = run_command('sh', '-c', 'printf %s "$EB_LOCAL_MESON_INSTALL_RPATH"', check: true).stdout()
    \\py.extension_module('gslj0', 'gslj0.c', link_args: ['-lgsl', '-lgslcblas'],
    \\                    install: true, install_rpath: rpath)
++ "\n";

/// The text of dev skbuild pyproject.
pub const dev_skbuild_pyproject =
    \\[build-system]
    \\requires = ["scikit-build-core"]
    \\build-backend = "scikit_build_core.build"
    \\
    \\[project]
    \\name = "gslj0"
    \\version = "0.0.1"
++ "\n";

/// The text of dev skbuild cmake.
pub const dev_skbuild_cmake =
    \\cmake_minimum_required(VERSION 3.15)
    \\project(gslj0 LANGUAGES C)
    \\find_package(Python COMPONENTS Development.Module REQUIRED)
    \\Python_add_library(gslj0 MODULE gslj0.c WITH_SOABI)
    \\target_link_libraries(gslj0 PRIVATE gsl gslcblas)
    \\install(TARGETS gslj0 DESTINATION .)
++ "\n";

/// The text of lang cargo.
pub const lang_cargo =
    \\[package]
    \\name = "hello"
    \\version = "0.0.1"
    \\edition = "2021"
++ "\n";

/// The text of lang answer jl.
pub const lang_answer_jl =
    \\ccall((:answer, "$W/libanswer.so"), Cint, ()) == 42 || error("answer")
++ "\n";

/// The text of lang addon.
pub const lang_addon =
    \\#include <node_api.h>
    \\static napi_value init(napi_env env, napi_value exports) {
    \\    napi_value v;
    \\    napi_create_int32(env, 42, &v);
    \\    napi_set_named_property(env, exports, "answer", v);
    \\    return exports;
    \\}
    \\NAPI_MODULE(addon, init)
++ "\n";

/// The text of lang description.
pub const lang_description =
    \\Package: pkga
    \\Version: 0.0.1
    \\Title: Tiny Compiled Package
    \\Description: A one-function package built to check the run path.
    \\License: MIT
    \\NeedsCompilation: yes
++ "\n";

/// The text of lang ext.
pub const lang_ext =
    \\#define PY_SSIZE_T_CLEAN
    \\#include <Python.h>
    \\static PyObject *answer(PyObject *self, PyObject *args) {
    \\    (void)self;
    \\    (void)args;
    \\    return PyLong_FromLong(42);
    \\}
    \\static PyMethodDef methods[] = {
    \\    {"answer", answer, METH_NOARGS, NULL},
    \\    {NULL, NULL, 0, NULL},
    \\};
    \\static struct PyModuleDef def = {PyModuleDef_HEAD_INIT, "ext", NULL, -1, methods};
    \\PyMODINIT_FUNC PyInit_ext(void) { return PyModule_Create(&def); }
++ "\n";

/// The text of static hello c.
pub const static_hello_c =
    \\#include <stdio.h>
    \\int main(void) { puts("hello-c"); return 0; }
++ "\n";

/// The text of static hello cc.
pub const static_hello_cc =
    \\#include <iostream>
    \\int main() { std::cout << "hello-cxx\n"; return 0; }
++ "\n";

/// The text of static cargo.
pub const static_cargo =
    \\[package]
    \\name = "hello"
    \\version = "0.1.0"
    \\edition = "2021"
++ "\n";

/// The text of static main rs.
pub const static_main_rs =
    \\fn main() { println!("hello-rs"); }
++ "\n";

/// The text of nix answer.
pub const nix_answer =
    \\int answer(void) { return 42; }
++ "\n";

/// The text of nix t.
pub const nix_t =
    \\int answer(void);
    \\int main(void) { return answer() == 42 ? 0 : 1; }
++ "\n";

/// The text of nix default.
pub const nix_default =
    \\let pkgs = import <nixpkgs> {};
    \\in pkgs.stdenv.mkDerivation {
    \\  name = "answer-link";
    \\  src = ./.;
    \\  buildPhase = ''
    \\    gcc t.c -L${root}/lib -lanswer -Wl,-rpath,${root}/lib -Wl,--disable-new-dtags -o a.out
    \\  '';
    \\  installPhase = "mkdir -p \$out";
    \\}
++ "\n";

/// The text of spack benchval.
pub const spack_benchval =
    \\import os
    \\
    \\from spack_repo.builtin.build_systems.generic import Package
    \\
    \\from spack.package import *
    \\
    \\
    \\class Benchval(Package):
    \\    """A library with one function, in two versions with one interface."""
    \\
    \\    homepage = "https://example.org"
    \\    has_code = False
    \\
    \\    version("1.1")
    \\    version("1.0")
    \\
    \\    depends_on("c", type="build")
    \\
    \\    def install(self, spec, prefix):
    \\        value = "2" if spec.satisfies("@1.1") else "1"
    \\        with open("v.c", "w") as f:
    \\            f.write("int val(void) { return %s; }\n" % value)
    \\        mkdirp(prefix.lib)
    \\        cc = Executable(os.environ["CC"])
    \\        cc("-shared", "-fPIC", "-Wl,-soname,libval.so.1", "-o", join_path(prefix.lib, "libval.so.1"), "v.c")
    \\        symlink("libval.so.1", join_path(prefix.lib, "libval.so"))
++ "\n";

/// The text of spack benchtool.
pub const spack_benchtool =
    \\import os
    \\
    \\from spack_repo.builtin.build_systems.generic import Package
    \\
    \\from spack.package import *
    \\
    \\
    \\class Benchtool$i(Package):
    \\    """A program that calls the library."""
    \\
    \\    homepage = "https://example.org"
    \\    has_code = False
    \\
    \\    version("1.0")
    \\
    \\    depends_on("c", type="build")
    \\    depends_on("benchval")
    \\
    \\    def install(self, spec, prefix):
    \\        with open("t.c", "w") as f:
    \\            f.write('#include <stdio.h>\nint val(void);\nint main(void) { printf("val %d\\n", val()); return 0; }\n')
    \\        mkdirp(prefix.bin)
    \\        mkdirp(join_path(prefix.lib, "pkgconfig"))
    \\        cc = Executable(os.environ["CC"])
    \\        cc("-o", join_path(prefix.bin, "tool"), "t.c", "-L" + spec["benchval"].prefix.lib, "-lval")
    \\        with open(join_path(prefix.lib, "pkgconfig", "tool.pc"), "w") as f:
    \\            f.write("Name: tool\nVersion: 1.0\nDescription: tool\nLibs: -L%s -lval\n" % spec["benchval"].prefix.lib)
++ "\n";

/// The text of mask hwcap.
pub const mask_hwcap =
    \\#include <stdio.h>
    \\#include <sys/auxv.h>
    \\int main(void)
    \\{
    \\    printf("hwcap=0x%lx hwcap2=0x%lx\n", getauxval(AT_HWCAP), getauxval(AT_HWCAP2));
    \\    return 0;
    \\}
++ "\n";

/// The text of mask x.
pub const mask_x =
    \\int add(int a, int b) { return a + b; }
++ "\n";

const DevelopFixture = struct {
    name: []const u8,
    fixture: []const u8,
    develop: []const u8,
};

const develop_fixtures = [_]DevelopFixture{
    .{ .name = "dev_gslj0", .fixture = dev_gslj0, .develop = "#define PY_SSIZE_T_CLEAN\n#include <Python.h>\n#include <gsl/gsl_sf_bessel.h>\nstatic PyObject *j0(PyObject *self, PyObject *args) {\n    double x;\n    (void)self;\n    if (!PyArg_ParseTuple(args, \"d\", &x)) return NULL;\n    return PyFloat_FromDouble(gsl_sf_bessel_J0(x));\n}\nstatic PyMethodDef methods[] = {\n    {\"j0\", j0, METH_VARARGS, NULL},\n    {NULL, NULL, 0, NULL},\n};\nstatic struct PyModuleDef moduledef = {\n    PyModuleDef_HEAD_INIT, \"gslj0\", NULL, -1, methods,\n};\nPyMODINIT_FUNC PyInit_gslj0(void) { return PyModule_Create(&moduledef); }\n" },
    .{ .name = "dev_fft", .fixture = dev_fft, .develop = "#include <fftw3.h>\n#include <omp.h>\n#include <stdio.h>\nint main(void) {\n    int n = 8; double in[8]; fftw_complex out[5];\n    for (int i = 0; i < n; i++) in[i] = i;\n    fftw_plan p = fftw_plan_dft_r2c_1d(n, in, out, FFTW_ESTIMATE);\n    fftw_execute(p);\n    printf(\"dc=%g threads=%d\\n\", out[0][0], omp_get_max_threads());\n    fftw_destroy_plan(p);\n    return out[0][0] == 28.0 ? 0 : 1;\n}\n" },
    .{ .name = "dev_mpi", .fixture = dev_mpi, .develop = "#include <mpi.h>\n#include <stdio.h>\nint main(int c, char **v) { int r; MPI_Init(&c, &v); MPI_Comm_rank(MPI_COMM_WORLD, &r); printf(\"rank %d\\n\", r); MPI_Finalize(); return 0; }\n" },
    .{ .name = "dev_cmake_gsl", .fixture = dev_cmake_gsl, .develop = "cmake_minimum_required(VERSION 3.20)\nproject(bessel C)\nfind_package(GSL REQUIRED)\nadd_executable(bessel bessel.c)\ntarget_link_libraries(bessel GSL::gsl)\ninstall(TARGETS bessel)\n" },
    .{ .name = "dev_bessel", .fixture = dev_bessel, .develop = "#include <gsl/gsl_sf_bessel.h>\n#include <stdio.h>\nint main(void) { double y = gsl_sf_bessel_J0(5.0); printf(\"J0(5) = %.6f\\n\", y); return y < -0.17 && y > -0.18 ? 0 : 1; }\n" },
    .{ .name = "dev_setup", .fixture = dev_setup, .develop = "from setuptools import setup, Extension\nsetup(\n    name=\"gslj0\",\n    version=\"0.0.1\",\n    ext_modules=[Extension(\"gslj0\", [\"gslj0.c\"], libraries=[\"gsl\", \"gslcblas\"])],\n)\n" },
    .{ .name = "dev_meson_pyproject", .fixture = dev_meson_pyproject, .develop = "[build-system]\nrequires = [\"meson-python\"]\nbuild-backend = \"mesonpy\"\n\n[project]\nname = \"gslj0\"\nversion = \"0.0.1\"\n" },
    .{ .name = "dev_meson_build", .fixture = dev_meson_build, .develop = "project('gslj0', 'c')\npy = import('python').find_installation()\nrpath = run_command('sh', '-c', 'printf %s \"$EB_LOCAL_MESON_INSTALL_RPATH\"', check: true).stdout()\npy.extension_module('gslj0', 'gslj0.c', link_args: ['-lgsl', '-lgslcblas'],\n                    install: true, install_rpath: rpath)\n" },
    .{ .name = "dev_skbuild_pyproject", .fixture = dev_skbuild_pyproject, .develop = "[build-system]\nrequires = [\"scikit-build-core\"]\nbuild-backend = \"scikit_build_core.build\"\n\n[project]\nname = \"gslj0\"\nversion = \"0.0.1\"\n" },
    .{ .name = "dev_skbuild_cmake", .fixture = dev_skbuild_cmake, .develop = "cmake_minimum_required(VERSION 3.15)\nproject(gslj0 LANGUAGES C)\nfind_package(Python COMPONENTS Development.Module REQUIRED)\nPython_add_library(gslj0 MODULE gslj0.c WITH_SOABI)\ntarget_link_libraries(gslj0 PRIVATE gsl gslcblas)\ninstall(TARGETS gslj0 DESTINATION .)\n" },
    .{ .name = "lang_cargo", .fixture = lang_cargo, .develop = "[package]\nname = \"hello\"\nversion = \"0.0.1\"\nedition = \"2021\"\n" },
    .{ .name = "lang_answer_jl", .fixture = lang_answer_jl, .develop = "ccall((:answer, \"$W/libanswer.so\"), Cint, ()) == 42 || error(\"answer\")\n" },
    .{ .name = "lang_addon", .fixture = lang_addon, .develop = "#include <node_api.h>\nstatic napi_value init(napi_env env, napi_value exports) {\n    napi_value v;\n    napi_create_int32(env, 42, &v);\n    napi_set_named_property(env, exports, \"answer\", v);\n    return exports;\n}\nNAPI_MODULE(addon, init)\n" },
    .{ .name = "lang_description", .fixture = lang_description, .develop = "Package: pkga\nVersion: 0.0.1\nTitle: Tiny Compiled Package\nDescription: A one-function package built to check the run path.\nLicense: MIT\nNeedsCompilation: yes\n" },
    .{ .name = "lang_ext", .fixture = lang_ext, .develop = "#define PY_SSIZE_T_CLEAN\n#include <Python.h>\nstatic PyObject *answer(PyObject *self, PyObject *args) {\n    (void)self;\n    (void)args;\n    return PyLong_FromLong(42);\n}\nstatic PyMethodDef methods[] = {\n    {\"answer\", answer, METH_NOARGS, NULL},\n    {NULL, NULL, 0, NULL},\n};\nstatic struct PyModuleDef def = {PyModuleDef_HEAD_INIT, \"ext\", NULL, -1, methods};\nPyMODINIT_FUNC PyInit_ext(void) { return PyModule_Create(&def); }\n" },
    .{ .name = "static_hello_c", .fixture = static_hello_c, .develop = "#include <stdio.h>\nint main(void) { puts(\"hello-c\"); return 0; }\n" },
    .{ .name = "static_hello_cc", .fixture = static_hello_cc, .develop = "#include <iostream>\nint main() { std::cout << \"hello-cxx\\n\"; return 0; }\n" },
    .{ .name = "static_cargo", .fixture = static_cargo, .develop = "[package]\nname = \"hello\"\nversion = \"0.1.0\"\nedition = \"2021\"\n" },
    .{ .name = "static_main_rs", .fixture = static_main_rs, .develop = "fn main() { println!(\"hello-rs\"); }\n" },
    .{ .name = "nix_answer", .fixture = nix_answer, .develop = "int answer(void) { return 42; }\n" },
    .{ .name = "nix_t", .fixture = nix_t, .develop = "int answer(void);\nint main(void) { return answer() == 42 ? 0 : 1; }\n" },
    .{ .name = "nix_default", .fixture = nix_default, .develop = "let pkgs = import <nixpkgs> {};\nin pkgs.stdenv.mkDerivation {\n  name = \"answer-link\";\n  src = ./.;\n  buildPhase = ''\n    gcc t.c -L${root}/lib -lanswer -Wl,-rpath,${root}/lib -Wl,--disable-new-dtags -o a.out\n  '';\n  installPhase = \"mkdir -p \\$out\";\n}\n" },
    .{ .name = "spack_benchval", .fixture = spack_benchval, .develop = "import os\n\nfrom spack_repo.builtin.build_systems.generic import Package\n\nfrom spack.package import *\n\n\nclass Benchval(Package):\n    \"\"\"A library with one function, in two versions with one interface.\"\"\"\n\n    homepage = \"https://example.org\"\n    has_code = False\n\n    version(\"1.1\")\n    version(\"1.0\")\n\n    depends_on(\"c\", type=\"build\")\n\n    def install(self, spec, prefix):\n        value = \"2\" if spec.satisfies(\"@1.1\") else \"1\"\n        with open(\"v.c\", \"w\") as f:\n            f.write(\"int val(void) { return %s; }\\n\" % value)\n        mkdirp(prefix.lib)\n        cc = Executable(os.environ[\"CC\"])\n        cc(\"-shared\", \"-fPIC\", \"-Wl,-soname,libval.so.1\", \"-o\", join_path(prefix.lib, \"libval.so.1\"), \"v.c\")\n        symlink(\"libval.so.1\", join_path(prefix.lib, \"libval.so\"))\n" },
    .{ .name = "mask_hwcap", .fixture = mask_hwcap, .develop = "#include <stdio.h>\n#include <sys/auxv.h>\nint main(void)\n{\n    printf(\"hwcap=0x%lx hwcap2=0x%lx\\n\", getauxval(AT_HWCAP), getauxval(AT_HWCAP2));\n    return 0;\n}\n" },
    .{ .name = "mask_x", .fixture = mask_x, .develop = "int add(int a, int b) { return a + b; }\n" },
};

/// A site tool state for a unit test, with its output written under DIR.
pub fn testSite(a: Allocator, dir: []const u8) !Site {
    var map = try std.testing.environ.createMap(a);
    defer map.deinit();
    const b = try a.create(common.env.Builder);
    b.* = launcher.builderFrom(a, &map);
    const e: launcher.Env = .{ .b = b };
    e.set("TMPDIR", dir);
    const log = launcher.fmt(a, "{s}/site.log", .{dir});
    const fd = try sys.openat(fsx.cwd, log, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    return .{
        .a = a,
        .e = e,
        .args = &.{},
        .shim = "",
        .here = dir,
        .label = "site-test",
        .out = fd,
        .err = fd,
    };
}

/// Write an executable script at PATH.
pub fn testScript(s: *Site, path: []const u8, body: []const u8) !void {
    if (s.write(path, body) != 0) return error.WriteFailed;
    if (s.run(&.{ "chmod", "755", path }, .quiet).code != 0) return error.ChmodFailed;
}

/// The bytes the develop here-document writes for the fixture NAME.
pub fn developOf(name: []const u8) []const u8 {
    for (develop_fixtures) |row| {
        if (std.mem.eql(u8, row.name, name)) return row.develop;
    }
    return "";
}

test "every fixture file holds the develop here-document bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try testscratch.dir(a, "site-fixtures");
    var s = try testSite(a, dir);
    defer sys.close(s.out);
    defer s.removeTree(dir);
    for (develop_fixtures) |row| {
        const path = launcher.fmt(a, "{s}/{s}", .{ dir, row.name });
        try std.testing.expectEqual(@as(u8, 0), s.write(path, row.fixture));
        const got = s.read(path) orelse return error.ReadFailed;
        try std.testing.expectEqualStrings(row.develop, got);
        try std.testing.expect(got.len > 0 and got[got.len - 1] == '\n');
    }
}

/// The benchtool package file that the unquoted develop here-document writes for index 7.
pub const develop_benchtool7 = "import os\n\nfrom spack_repo.builtin.build_systems.generic import Package\n\nfrom spack.package import *\n\n\nclass Benchtool7(Package):\n    \"\"\"A program that calls the library.\"\"\"\n\n    homepage = \"https://example.org\"\n    has_code = False\n\n    version(\"1.0\")\n\n    depends_on(\"c\", type=\"build\")\n    depends_on(\"benchval\")\n\n    def install(self, spec, prefix):\n        with open(\"t.c\", \"w\") as f:\n            f.write('#include <stdio.h>\\nint val(void);\\nint main(void) { printf(\"val %d\\\\n\", val()); return 0; }\\n')\n        mkdirp(prefix.bin)\n        mkdirp(join_path(prefix.lib, \"pkgconfig\"))\n        cc = Executable(os.environ[\"CC\"])\n        cc(\"-o\", join_path(prefix.bin, \"tool\"), \"t.c\", \"-L\" + spec[\"benchval\"].prefix.lib, \"-lval\")\n        with open(join_path(prefix.lib, \"pkgconfig\", \"tool.pc\"), \"w\") as f:\n            f.write(\"Name: tool\\nVersion: 1.0\\nDescription: tool\\nLibs: -L%s -lval\\n\" % spec[\"benchval\"].prefix.lib)\n";
