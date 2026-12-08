Hardened `eb-local closure` verification, tar extraction, planning, and `lmod-cache` traversal:

- Fail closed when `closure.allowed_signers` cannot be loaded during signed grant verification instead of falling back to self-signed key checks.
- Enforce the closure trust invariant (`--expect`, `--allowed-signers`, or `--ledger-pubkey`) and accept `--ledger-proof` / `--ledger-pubkey` in `closure exec`.
- Reject PAX header length overflows, negative/overflowing GNU base-256 sizes, and absolute symlinks outside `software/` trees in `closure_tar`; apply deferred directory permissions strictly deepest-first and add a `parseTar` fuzz test.
- Verify manifest mode parity in `closure verify`, enforce structured JSON `action == "closure"` digest binding in `closure_ledger`, and enforce OpenSSH `namespaces="..."` options in `closure_sig`.
- Normalize `source_prefix` in `hashModuleTreeNormalized`, record `rel_tree` in `DeltaReq`, validate RFC 3339 UTC `expires_at` in `verifyGrant`, match `-----END ... PRIVATE KEY-----` in `scrubLogBytes`, handle multi-line Lua deps and strings/comments in `.eb` dependency lists, and track multi-tree requested matches across all trees.
- Use `isDirEntry` in `lmodcache.softwareRoots` for filesystems returning `DT_UNKNOWN`, use `geteuid()` in `secrets.fromFile`, preserve read-only file bits in `ensureGroupPerms`, read relocated category symlinks from the staged tree on import, and repair `README.md` doc links and `release.yml` test-seam checks.
