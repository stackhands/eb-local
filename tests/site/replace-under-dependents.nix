{ n ? 10, salt ? "a" }:
let
  pkgs = import <nixpkgs> { };
  val = v: pkgs.runCommandCC "val-1.${toString v}" { } ''
    printf 'int val(void) { return ${toString v}; } /* ${salt} */\n' > v.c
    mkdir -p $out/lib
    $CC -shared -fPIC -Wl,-soname,libval.so.1 -o $out/lib/libval.so.1 v.c
    ln -s libval.so.1 $out/lib/libval.so
  '';
  v1 = val 1;
  v2 = val 2;
  tool = i: pkgs.runCommandCC "tool${toString i}-1.0" { } ''
    printf '#include <stdio.h>\nint val(void);\nint main(void) { printf("val %%d tool ${toString i}\\n", val()); return 0; }\n' > t.c
    mkdir -p $out/bin $out/lib/pkgconfig
    $CC -o $out/bin/tool t.c -L${v1}/lib -lval -Wl,-rpath,${v1}/lib
    printf 'Name: tool\nVersion: 1.0\nDescription: tool\nLibs: -L%s/lib -lval\n' ${v1} > $out/lib/pkgconfig/tool.pc
  '';
  all = pkgs.linkFarm "all-tools" (builtins.genList (i: { name = "tool${toString i}"; path = tool i; }) n);
in
{
  orig = all;
  new = v2;
  grafted = pkgs.replaceDependencies {
    drv = all;
    replacements = [ { oldDependency = v1; newDependency = v2; } ];
  };
}
