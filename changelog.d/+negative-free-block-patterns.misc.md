The capacity checks read minus two, minus one hundred, the smallest signed value and the high bit as no free bytes.
The inode count stays as reported.
A zero fragment size uses the block size for a positive available count.
The free-block count stays positive, so the sign is taken from the available count.
