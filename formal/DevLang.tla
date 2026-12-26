---- MODULE DevLang ----
\* Models langGuards, scrubDev, writeCabal and cabalConfig in src/envapply.zig.
EXTENDS Integers, Sequences

CONSTANT FillUnset
CONSTANT KeepUser
CONSTANT NodeNeedsModule
CONSTANT CabalNeedsGhc
CONSTANT CabalKeepsUser
CONSTANT CabalWrites
CONSTANT ScrubOnlyWhenOn
CONSTANT LoseType
CONSTANT CabalSection

VARIABLES
    phase,
    pythonBefore,
    python,
    node,
    nodeLoaded,
    ghcLoaded,
    cabalBefore,
    cabalConfig,
    cabalWritten,
    clearOn,
    paths,
    ghcOptionsPlace

vars == <<phase, pythonBefore, python, node, nodeLoaded, ghcLoaded, cabalBefore, cabalConfig, cabalWritten, clearOn, paths, ghcOptionsPlace>>

Slots == {"unset", "user", "guard"}

Fill(s) ==
    IF s = "unset" THEN IF FillUnset THEN "guard" ELSE "unset"
    ELSE IF s = "user" THEN IF KeepUser THEN "user" ELSE "guard"
    ELSE s

CabalDue == (ghcLoaded \/ ~CabalNeedsGhc) /\ (cabalConfig = "unset" \/ ~CabalKeepsUser)

CabalLine(indented, key) == [indented |-> indented, key |-> key]

CabalLayout ==
    << CabalLine(FALSE, "extra-lib-dirs"),
       CabalLine(FALSE, "extra-include-dirs"),
       CabalLine(FALSE, "program-default-options"),
       CabalLine(CabalSection, "ghc-options") >>

EarlierHeaders(i) == {j \in 1 .. (i - 1) : ~CabalLayout[j].indented}

NearestHeader(i) == CHOOSE j \in EarlierHeaders(i) : \A k \in EarlierHeaders(i) : k <= j

PlaceOf(i) ==
    IF ~CabalLayout[i].indented \/ EarlierHeaders(i) = {} THEN "top"
    ELSE IF CabalLayout[NearestHeader(i)].key = "program-default-options" THEN "program-default-options"
    ELSE "top"

GhcOptionsLines == {i \in 1 .. Len(CabalLayout) : CabalLayout[i].key = "ghc-options"}

LayoutGhcOptionsPlace == {PlaceOf(i) : i \in GhcOptionsLines}

Init ==
    /\ phase = "start"
    /\ pythonBefore \in {"unset", "user"}
    /\ python = pythonBefore
    /\ node \in {"unset", "user"}
    /\ nodeLoaded \in BOOLEAN
    /\ ghcLoaded \in BOOLEAN
    /\ cabalBefore \in {"unset", "user"}
    /\ cabalConfig = cabalBefore
    /\ cabalWritten = FALSE
    /\ clearOn \in BOOLEAN
    /\ paths = "mixed"
    /\ ghcOptionsPlace = {}

Scrub ==
    /\ phase = "start"
    /\ phase' = IF LoseType THEN "lost" ELSE "scrubbed"
    /\ paths' = IF ScrubOnlyWhenOn
                 THEN IF clearOn THEN "clean" ELSE paths
                 ELSE IF clearOn THEN paths ELSE "clean"
    /\ UNCHANGED <<pythonBefore, python, node, nodeLoaded, ghcLoaded, cabalBefore, cabalConfig, cabalWritten, clearOn, ghcOptionsPlace>>

Guards ==
    /\ phase = "scrubbed"
    /\ phase' = "done"
    /\ python' = Fill(python)
    /\ node' = IF nodeLoaded \/ ~NodeNeedsModule THEN Fill(node) ELSE node
    /\ cabalWritten' = IF CabalDue THEN CabalWrites ELSE FALSE
    /\ cabalConfig' = IF CabalDue /\ CabalWrites THEN "guard" ELSE cabalConfig
    /\ ghcOptionsPlace' = IF CabalDue /\ CabalWrites THEN LayoutGhcOptionsPlace ELSE ghcOptionsPlace
    /\ UNCHANGED <<pythonBefore, nodeLoaded, ghcLoaded, cabalBefore, clearOn, paths>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Scrub \/ Guards \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "scrubbed", "done"}
    /\ pythonBefore \in {"unset", "user"}
    /\ python \in Slots
    /\ node \in Slots
    /\ nodeLoaded \in BOOLEAN
    /\ ghcLoaded \in BOOLEAN
    /\ cabalBefore \in {"unset", "user"}
    /\ cabalConfig \in Slots
    /\ cabalWritten \in BOOLEAN
    /\ clearOn \in BOOLEAN
    /\ paths \in {"mixed", "clean"}
    /\ ghcOptionsPlace \subseteq {"top", "program-default-options"}

PythonGuarded == phase = "done" => python # "unset"
UserPythonStays == pythonBefore = "user" => python = "user"
NodeGuarded == (phase = "done" /\ nodeLoaded) => node # "unset"
NodeUntouchedWithoutModule == (phase = "done" /\ ~nodeLoaded) => node # "guard"
CabalNeedsGhcModule == ~ghcLoaded => ~cabalWritten /\ cabalConfig = cabalBefore
CabalWrittenWhenLoaded == (phase = "done" /\ ghcLoaded /\ cabalBefore = "unset") => cabalWritten /\ cabalConfig = "guard"
CabalKeepsUserConfig == cabalBefore = "user" => ~cabalWritten /\ cabalConfig = "user"
CabalGhcOptionsInSection == cabalWritten => ghcOptionsPlace = {"program-default-options"}
ForeignScrubFollowsSetting == phase # "start" => (paths = "clean") = clearOn
====
