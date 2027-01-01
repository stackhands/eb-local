---- MODULE SourceFetch ----
\* Models the steps "restore the cached pigz source", "fetch the pigz source, checked"
\* and "cache the verified pigz source" in .github/workflows/workstation.yml
\* and .github/workflows/arm-mask.yml.
EXTENDS Integers

CONSTANTS
    TrustCache,
    SaveEarly,
    GiveUpEarly,
    IgnoreCache,
    LoseType

VARIABLES phase, restored, hit, replies, at, round, got, built, saved

vars == <<phase, restored, hit, replies, at, round, got, built, saved>>

Replies == {"good", "bad", "down"}
Sources == 3
Rounds == 2

Init ==
    /\ phase = "restore"
    /\ restored \in {"none", "good", "bad"}
    /\ hit = (restored # "none")
    /\ replies \in [1..Sources -> Replies]
    /\ at = 1
    /\ round = 1
    /\ got = "none"
    /\ built = "none"
    /\ saved = "none"

Restore ==
    /\ phase = "restore"
    /\ IF (restored = "good" /\ ~IgnoreCache) \/ (TrustCache /\ hit)
       THEN /\ built' = restored
            /\ phase' = "done"
       ELSE /\ UNCHANGED built
            /\ phase' = IF LoseType THEN "lost" ELSE "download"
    /\ UNCHANGED <<restored, hit, replies, at, round, got, saved>>

Download ==
    /\ phase = "download"
    /\ got' = replies[at]
    /\ saved' = IF SaveEarly /\ ~hit /\ replies[at] # "down" THEN replies[at] ELSE saved
    /\ phase' = "check"
    /\ UNCHANGED <<restored, hit, replies, at, round, built>>

Accept ==
    /\ phase = "check"
    /\ got = "good"
    /\ built' = got
    /\ phase' = "save"
    /\ UNCHANGED <<restored, hit, replies, at, round, got, saved>>

Reject ==
    /\ phase = "check"
    /\ got # "good"
    /\ IF at < Sources /\ ~GiveUpEarly
       THEN /\ at' = at + 1
            /\ UNCHANGED round
            /\ phase' = "download"
       ELSE IF round < Rounds
       THEN /\ at' = 1
            /\ round' = round + 1
            /\ phase' = "download"
       ELSE /\ UNCHANGED <<at, round>>
            /\ phase' = "failed"
    /\ UNCHANGED <<restored, hit, replies, got, built, saved>>

Save ==
    /\ phase = "save"
    /\ saved' = IF hit THEN saved ELSE built
    /\ phase' = "done"
    /\ UNCHANGED <<restored, hit, replies, at, round, got, built>>

Done ==
    /\ phase \in {"done", "failed"}
    /\ UNCHANGED vars

Next == Restore \/ Download \/ Accept \/ Reject \/ Save \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"restore", "download", "check", "save", "done", "failed"}
    /\ restored \in {"none", "good", "bad"}
    /\ hit \in BOOLEAN
    /\ replies \in [1..Sources -> Replies]
    /\ at \in 1..Sources
    /\ round \in 1..Rounds
    /\ got \in Replies \cup {"none"}
    /\ built \in {"none", "good", "bad"}
    /\ saved \in {"none", "good", "bad"}

AnyGood == \E s \in 1..Sources : replies[s] = "good"
FirstGood == CHOOSE s \in 1..Sources : replies[s] = "good" /\ \A t \in 1..(s - 1) : replies[t] # "good"

BuildOnlyVerified == built \in {"none", "good"} /\ (phase = "done" => built = "good")

CacheOnlyVerified == saved \in {"none", "good"} /\ (hit => saved = "none")

FallbackFindsVerified ==
    /\ phase = "failed" => restored # "good" /\ ~AnyGood
    /\ (phase = "done" /\ restored # "good") => AnyGood /\ at = FirstGood

VerifiedHitSkipsSources == restored = "good" => got = "none"
====
