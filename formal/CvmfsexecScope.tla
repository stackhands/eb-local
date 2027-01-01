---- MODULE CvmfsexecScope ----
\* Models readMark, inside and lookup in src/cvmfsexec.zig and cvmfsexecProgram and enterCvmfsexec in src/main.zig.
EXTENDS Integers

CONSTANTS
    DropDescendant,
    KeepForeign,
    DropUnreadable,
    IgnoreHostIds,
    ItselfFirst,
    SkipPath,
    SearchSlashed,
    LoseType

VARIABLES
    phase,
    named,
    slashed,
    checkout,
    itself,
    present,
    onPath,
    source,
    makesNamespace,
    place,
    value,
    cmdfd,
    hostIds,
    mark,
    inside

inputs == <<named, slashed, checkout, itself, present, onPath, makesNamespace, place, value, cmdfd, hostIds>>
vars == <<phase, named, slashed, checkout, itself, present, onPath, source, makesNamespace, place, value, cmdfd, hostIds, mark, inside>>

Places == {"inner", "sameHostJob", "otherHostJob", "unreadable"}
Values == {"unset", "garbled", "recorded"}
Sources == {"none", "checkout", "itself", "path", "missing"}
Marks == {"none", "absent", "held", "foreign"}

Init ==
    /\ phase = "start"
    /\ named \in BOOLEAN
    /\ slashed \in BOOLEAN
    /\ checkout \in BOOLEAN
    /\ itself \in BOOLEAN
    /\ present \in BOOLEAN
    /\ onPath \in BOOLEAN
    /\ source = "none"
    /\ makesNamespace \in BOOLEAN
    /\ place \in Places
    /\ value \in Values
    /\ cmdfd \in BOOLEAN
    /\ hostIds \in BOOLEAN
    /\ mark = "none"
    /\ inside = FALSE

ByPath == IF onPath THEN "path" ELSE "missing"

Lookup ==
    IF ~named THEN ByPath
    ELSE IF itself /\ ItselfFirst THEN "itself"
    ELSE IF checkout THEN "checkout"
    ELSE IF itself THEN "itself"
    ELSE IF (slashed /\ ~SearchSlashed) \/ present THEN "missing"
    ELSE IF SkipPath THEN "missing"
    ELSE ByPath

Holds ==
    CASE place = "inner" -> (makesNamespace \/ ~DropDescendant)
      [] place = "sameHostJob" -> FALSE
      [] place = "otherHostJob" -> KeepForeign
      [] OTHER -> TRUE

ReadMark ==
    CASE value = "unset" -> "absent"
      [] value = "garbled" -> (IF DropUnreadable THEN "foreign" ELSE "held")
      [] OTHER -> (IF Holds THEN "held" ELSE "foreign")

Inside(m) == m = "held" \/ (cmdfd /\ (~hostIds \/ IgnoreHostIds))

Find ==
    /\ phase = "start"
    /\ source' = Lookup
    /\ phase' = IF Lookup = "missing" THEN "done" ELSE "entered"
    /\ UNCHANGED <<inputs, mark, inside>>

Judge ==
    /\ phase = "entered"
    /\ phase' = IF LoseType THEN "lost" ELSE "judged"
    /\ mark' = ReadMark
    /\ inside' = Inside(ReadMark)
    /\ UNCHANGED <<inputs, source>>

Done ==
    /\ phase \in {"done", "judged"}
    /\ UNCHANGED vars

Next == Find \/ Judge \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"start", "entered", "done", "judged"}
    /\ named \in BOOLEAN
    /\ slashed \in BOOLEAN
    /\ checkout \in BOOLEAN
    /\ itself \in BOOLEAN
    /\ present \in BOOLEAN
    /\ onPath \in BOOLEAN
    /\ source \in Sources
    /\ makesNamespace \in BOOLEAN
    /\ place \in Places
    /\ value \in Values
    /\ cmdfd \in BOOLEAN
    /\ hostIds \in BOOLEAN
    /\ mark \in Marks
    /\ inside \in BOOLEAN

Judged == mark # "none"

MarkHoldsUnderEntry ==
    (Judged /\ value = "recorded" /\ place = "inner") => (mark = "held" /\ inside)

ForeignMarkLapses ==
    (Judged /\ value = "recorded" /\ place \in {"sameHostJob", "otherHostJob"}) => mark = "foreign"

UnreadableMarkHolds ==
    (Judged /\ (value = "garbled" \/ (value = "recorded" /\ place = "unreadable"))) => (mark = "held" /\ inside)

CmdfdNeedsUserNamespace ==
    (Judged /\ mark # "held") => inside = (cmdfd /\ ~hostIds)

LookupKeepsLocalOrder ==
    (phase # "start" /\ named /\ (checkout \/ itself)) => source = (IF checkout THEN "checkout" ELSE "itself")

BareAbsentNameUsesPath ==
    (phase # "start" /\ named /\ ~slashed /\ ~checkout /\ ~itself /\ ~present /\ onPath) => source = "path"

SlashedNameSkipsPath ==
    (phase # "start" /\ named /\ slashed) => source # "path"
====
