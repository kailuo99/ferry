# FerryCheck source

Based on [ntfsprogs-plus](https://github.com/ntfsprogs-plus/ntfsprogs-plus/tree/9cd989100e33623b0acd44c2edc14b6c8c89229b) release 1.0.0. See COPYING, COPYING.LIB, AUTHORS, CREDITS and individual files. The upstream source archive SHA-256 is 7c8f5db9c64396bcacd307fb198757842970ffa0fdf13b2593cc7ee0863fa976.

This subset includes the checker, its library sources for Unix, headers and the macOS arm64 config.h. The FerryCheck Xcode target compiles and signs the command line executable without any privileged entitlements.

Changes by Qingdu on 2026-12-20 include the descriptor-only entry point in src/ferry.c, a SHA-256 comparison of file names and data streams, reverse directory lookup, conservative link reconciliation, restricted repair choices in libntfs/problem.c, flag preservation in libntfs/volume.c, checked flushes and inherited descriptors in libntfs/unix_io.c, and a restricted checker in src/ntfsck.c. Journal resets and implicit creation of lost+found are disabled. Only the host's private working image may be modified.

The optional log-size adjustment only appends checked 0xff bytes to a small, entirely blank mkntfs log on a narrowly recognized NTFS 3.1 layout. It never shortens a log. Any detected transaction or ambiguous layout stops recovery. The adjustment is separate from the read-only audit and is followed by a fresh consistency check and a comparison of logical stream digests.
