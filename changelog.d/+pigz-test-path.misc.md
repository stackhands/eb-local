The pigz-path site test searches its own bin directory and a private tools directory.
A pigz installed on the host can no longer satisfy that lookup.
A separate site test narrows PATH to a directory without env inside an open session.
