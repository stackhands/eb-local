Lean 4 checks `graceDeadline` and `reapBesideLeader`.
One Temporal Logic of Actions model checks that classification leaves the full grace in place.
Another model checks that an exit between the two scans is reaped.
A deadline taken before classification fails the grace check.
A model that skips the confirming scan fails the reap check.
