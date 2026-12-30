---- MODULE VersionClass ----
\* Models oneSegment and variantOk in src/launcher.zig, lmod_init in src/main.zig, and build_head, build_tail and extend_script in src/legacy_explain.zig.
EXTENDS Naturals

CONSTANT SpelledVersion
CONSTANT SpelledVariant

VARIABLES
    phase,
    byte,
    utf8,
    zigVer,
    shellVer,
    zigVar,
    shellVar

vars == <<phase, byte, utf8, zigVer, shellVer, zigVar, shellVar>>

Bytes == {"ascii", "plus", "nonAscii", "slash"}

ZigVersion(b) == b = "ascii"
ZigVariant(b) == b \in {"ascii", "plus"}

ShellKeeps(spelled, u, plusAllowed, b) ==
    IF b = "ascii" THEN TRUE
    ELSE IF b = "plus" THEN plusAllowed
    ELSE IF b = "slash" THEN FALSE
    ELSE IF spelled THEN FALSE
    ELSE u

Init ==
    /\ phase = "start"
    /\ byte = "ascii"
    /\ utf8 = FALSE
    /\ zigVer = FALSE
    /\ shellVer = FALSE
    /\ zigVar = FALSE
    /\ shellVar = FALSE

Choose ==
    /\ phase = "start"
    /\ phase' = "chosen"
    /\ byte' \in Bytes
    /\ utf8' \in BOOLEAN
    /\ zigVer' = ZigVersion(byte')
    /\ shellVer' = ShellKeeps(SpelledVersion, utf8', FALSE, byte')
    /\ zigVar' = ZigVariant(byte')
    /\ shellVar' = ShellKeeps(SpelledVariant, utf8', TRUE, byte')

Done ==
    /\ phase = "chosen"
    /\ UNCHANGED vars

Next == Choose \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "chosen"}
    /\ byte \in Bytes
    /\ utf8 \in BOOLEAN

VersionAgrees ==
    phase = "chosen" => shellVer = zigVer

VariantAgrees ==
    phase = "chosen" => shellVar = zigVar

NonAsciiRefused ==
    phase = "chosen" => (byte = "nonAscii" => (~shellVer /\ ~shellVar))
====
