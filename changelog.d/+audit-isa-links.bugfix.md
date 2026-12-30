`eb-local audit-isa`, and the audit that follows a managed build, pass over a symbolic link in the audited tree without a report again.
From 3.17.3 each link was reported as `symbolic link is not followed` and failed the audit, so a build whose install has a `lib64` link or a versioned library link ended with a non-zero status after EasyBuild had succeeded.
A link is still not followed.
