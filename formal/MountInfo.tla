---- MODULE MountInfo ----
\* Models unescape, unescapeInto and entries in zig-common src/mountinfo.zig
\* and their callers mountOf in src/storage.zig, bindSource and hostLibs in src/foreign.zig,
\* classify in src/cvmfs.zig, remountMountinfoLine in src/vm.zig and mountsUnder in src/mirror.zig.
EXTENDS Integers, Sequences

CONSTANTS
    RefuseHigh,
    AcceptFour,
    KeepSourceLess,
    DropOptions,
    IgnoreRoom,
    KeepFormer,
    ReadAll,
    LoseType

VARIABLES phase, caller, parser, lines, at, pos, out, over, room, table, seen

vars == <<phase, caller, parser, lines, at, pos, out, over, room, table, seen>>

Callers == {"storage", "foreign", "cvmfs", "vm", "mirror"}
Shapes == {[sep |-> TRUE, head |-> 6, tail |-> 2], [sep |-> TRUE, head |-> 5, tail |-> 2],
           [sep |-> FALSE, head |-> 6, tail |-> 2], [sep |-> TRUE, head |-> 4, tail |-> 2],
           [sep |-> TRUE, head |-> 6, tail |-> 1]}
Windows == {<<92, a, b, 55>> : <<a, b>> \in {48, 51, 52} \X {48, 55, 56}}
Others == {<<92, 92, 48, 52, 48>>, <<97, 92, 48, 52>>, <<97, 255>>}
Inputs == Windows \cup Others

Line(i, s, t) == [id |-> i, sep |-> s.sep, head |-> s.head, tail |-> s.tail, text |-> t]

Init ==
    /\ phase = "bind"
    /\ caller \in Callers
    /\ parser = "none"
    /\ \E s \in Shapes, t \in Inputs :
          lines = <<Line(1, s, t), Line(2, [sep |-> TRUE, head |-> 6, tail |-> 2], <<97>>)>>
    /\ at = 1
    /\ pos = 1
    /\ out = <<>>
    /\ over = FALSE
    /\ room \in {1, 4}
    /\ table = <<>>
    /\ seen = <<>>

ParserOf(c) == IF KeepFormer /\ c = "mirror" THEN "former" ELSE "shared"

Octal(x) == 48 <= x /\ x <= 55
Lead(x) == 48 <= x /\ x <= (IF RefuseHigh THEN 50 ELSE IF AcceptFour THEN 52 ELSE 51)
Value(a, b, c) == 64 * (a - 48) + 8 * (b - 48) + (c - 48)

Cur == lines[at]
Text == Cur.text

IsEscape(i) ==
    /\ Text[i] = 92
    /\ i + 3 <= Len(Text)
    /\ Lead(Text[i + 1])
    /\ Octal(Text[i + 2])
    /\ Octal(Text[i + 3])

Keeps(l) ==
    IF caller = "vm" THEN l.head >= 5
    ELSE l.sep /\ l.head >= 5 /\ l.tail >= (IF KeepSourceLess THEN 1 ELSE 2)

Bind ==
    /\ phase = "bind"
    /\ parser' = ParserOf(caller)
    /\ phase' = IF LoseType THEN "lost" ELSE "line"
    /\ UNCHANGED <<caller, lines, at, pos, out, over, room, table, seen>>

NextLine ==
    /\ at' = at + 1
    /\ phase' = IF at = 2 THEN "read" ELSE "line"
    /\ pos' = 1
    /\ out' = <<>>
    /\ over' = FALSE

Check ==
    /\ phase = "line"
    /\ IF Keeps(Cur) THEN (phase' = "decode") /\ UNCHANGED <<at, pos, out, over>>
       ELSE NextLine
    /\ UNCHANGED <<caller, parser, lines, room, table, seen>>

Decode ==
    /\ phase = "decode"
    /\ pos <= Len(Text)
    /\ ~over
    /\ IF caller = "vm" /\ Len(out) >= room /\ ~IgnoreRoom
       THEN (over' = TRUE) /\ UNCHANGED <<pos, out>>
       ELSE /\ UNCHANGED over
            /\ out' = Append(out, IF IsEscape(pos) THEN Value(Text[pos + 1], Text[pos + 2], Text[pos + 3]) ELSE Text[pos])
            /\ pos' = pos + (IF IsEscape(pos) THEN 4 ELSE 1)
    /\ UNCHANGED <<phase, caller, parser, lines, at, room, table, seen>>

Record ==
    /\ phase = "decode"
    /\ over \/ pos > Len(Text)
    /\ table' = Append(table, [id |-> at, target |-> out, over |-> over,
                               options |-> (Cur.head >= 6 /\ ~DropOptions)])
    /\ NextLine
    /\ UNCHANGED <<caller, parser, lines, room, seen>>

Read ==
    /\ phase = "read"
    /\ seen' = IF caller = "storage" /\ ~ReadAll THEN SelectSeq(table, LAMBDA e : e.options) ELSE table
    /\ phase' = "done"
    /\ UNCHANGED <<caller, parser, lines, at, pos, out, over, room, table>>

Done ==
    /\ phase = "done"
    /\ UNCHANGED vars

Next == Bind \/ Check \/ Decode \/ Record \/ Read \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"bind", "line", "decode", "read", "done"}
    /\ caller \in Callers
    /\ parser \in {"none", "shared", "former"}
    /\ Len(lines) = 2
    /\ at \in 1..3
    /\ pos \in 1..6
    /\ Len(out) <= 5
    /\ over \in BOOLEAN
    /\ room \in {1, 4}
    /\ Len(table) <= 2
    /\ Len(seen) <= 2

ValidWindow(t) == t \in Windows /\ t[2] \in {48, 51} /\ t[3] \in {48, 55}
Expected(t) ==
    IF ValidWindow(t) THEN <<(IF t[2] = 48 THEN 0 ELSE 192) + (IF t[3] = 48 THEN 0 ELSE 56) + 7>>
    ELSE IF t = <<92, 92, 48, 52, 48>> THEN <<92, 32>>
    ELSE t
WellFormed(l) == l.sep /\ l.head \in {5, 6} /\ l.tail = 2
Parsed(l) == IF caller = "vm" THEN l.head \in {5, 6} ELSE WellFormed(l)
Fits(t) == caller # "vm" \/ Len(Expected(t)) <= room
Entries == 1..Len(table)
Src(k) == lines[table[k].id]

EscapeDecoded ==
    \A k \in Entries : (Expected(Src(k).text) # Src(k).text /\ Fits(Src(k).text)) =>
        table[k].target = Expected(Src(k).text)

BadEscapeStays ==
    \A k \in Entries : (Expected(Src(k).text) = Src(k).text /\ Fits(Src(k).text)) =>
        table[k].target = Src(k).text

BufferLimit == \A k \in Entries : table[k].over = ~Fits(Src(k).text)

LinesKeptInOrder ==
    phase \in {"read", "done"} =>
        [k \in Entries |-> table[k].id] =
            (IF Parsed(lines[1]) THEN <<1, 2>> ELSE <<2>>)

OptionsFollowSixthField ==
    \A k \in Entries : table[k].options = (Src(k).head = 6)

CallerUsesShared == phase # "bind" => parser = "shared"

CallerReadsItsLines ==
    phase = "done" =>
        [k \in 1..Len(seen) |-> seen[k].id] =
            (IF Parsed(lines[1]) /\ (caller # "storage" \/ lines[1].head = 6) THEN <<1, 2>> ELSE <<2>>)
====
