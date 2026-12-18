The audit walk borrows one dent buffer for the whole walk.
That buffer is not charged to the caller.
The walk test expects a peak of zero on root, lib and sub.
An arena test bounds eight child directories under 200000 bytes.
The rebind plan reads each file into its own arena.
It copies out the planned bytes and a refusal.
The file arena uses the page allocator passed into the walk.
The directory buffer of the plan is freed with the page allocator.
Paths the plan does not keep live on a scratch arena until it returns.
Before, it kept every file it read until exit.
A scratch test requires that page peak to reach the padded file.
A freed block longer than the padded file holds those padded bytes.
The recorded limit is a plant that reads the random tail back.
The plant reads that tail from the file.
That read is equivalent to holding the file.
a plant that reads PadDigest.key by name in the same test.
