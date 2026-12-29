Three vaults, and what the server had of their accounts. The last version that wrote letters without the account ids in them (format 1, commit aaddb57) made these files, and `../accounts.rs` checks that this version goes on with them. The code here can't make them again.

Ada (account 1) has one Mac, Ben (account 2) has two. The vault key is `KEY` in `rolltop-sync/tests/common`, and the clock started at `Time::new()`.

1. Ada wrote "Hello" to Ben. Both of his Macs read it, and the first one answered "Re: Hello". So Ada's session with the first Mac has had an answer, and the one with the second hasn't.
2. Ada sent "On its way", which waits on the server for both Macs.
3. Ada sent "No answer", and the connection was lost before it reached the server. Its envelopes are ready in the outbox.
4. Ada wrote "Never tried", and nothing has tried to send it.

One-time prekeys that nobody had used were deleted, to keep the files small.
