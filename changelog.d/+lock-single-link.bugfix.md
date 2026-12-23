A lock file that has more than one hard link is refused with `cannot lock PATH: not a regular file owned by you with a single link`.
In a directory that a group writes, another member could make the lock name a second link to a file of yours, and taking the lock then set that file to mode 0600 and replaced its content with the lock holder record.
