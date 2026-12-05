Command-line tests for lmod-cache spider, verify and prefix runs execute under zig build cli.
The Python methods those tests replace are deleted in the same change.
The file tests/test_lmod_cache.py keeps the module stand-in string, because the write-close tests still import it.
