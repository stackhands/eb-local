`eb-local closure import` and `closure exec` drop write permission for the group and for others from every file and directory mode in an archive.
An archive that records `0777` or `0666` was extracted with those modes, which left the tree open to every member of a group that can reach the destination.
An import into a shared project directory still grants the group the owner's permissions afterwards.
