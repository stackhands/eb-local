Two `eb-local` processes that write the RPATH wrappers of one build environment at the same moment both succeed.
The second process found a link that the first had just made and stopped with `cannot write RPATH wrappers ... (Unsafe)`, so `eb-local dev` calls that ran side by side for one prefix failed until the directory existed.
A link that appears during the write passes when it is the caller's own link to this `eb-local`; any other file at that name is still refused.
