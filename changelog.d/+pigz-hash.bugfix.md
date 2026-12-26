The site build job forgets the pigz path that Bash remembered before it runs `command -v pigz`.
When pigz is gone, that lookup fails and replaces pigz-path.
