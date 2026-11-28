# Experimental AMD / 16 GiB profile

`Play-AMD-16GB.cmd` starts the release build with:

- Series S scene size (720p internal render) and the game's own upscaling;
- a 30 FPS cap;
- one pipeline worker, `VICTORY_THIN=0`, `VICTORY_JOIN_PARTS=1`;
- on-demand texture levels;
- frame generation disabled for the baseline.

This is a conservative test profile, not a measured performance result. The repository's memory investigation recorded system commit peaks around 32 GiB even on a 32 GiB PC. Reducing worker count may reduce temporary build pressure, but cannot prove that the complete game will fit in 16 GiB physical RAM. Keep the Windows page file system-managed on an SSD, close other memory-heavy applications, and monitor Task Manager > Performance > Memory > Committed. Do not disable the page file.

## FSR 3 limitation in this source tree

Although the launcher can select `fsr` and download AMD FidelityFX DLLs, `crates/victory-gpu/src/streamline.rs` explicitly refuses FSR frame generation unless `available.dlss` is true (`fsr_needs_dlss`). The current implementation therefore does not provide a working FSR 3 frame-generation path for an AMD Radeon GPU without DLSS. The AMD DLLs by themselves do not remove this dependency. The profile intentionally does not claim otherwise.

The profile uses the game's Series S rendering path; this is not the same as AMD FSR 3 Super Resolution. A true AMD FSR 3/FSR 3.1 upscaler integration would require implementation and testing in the rendering code, not just changing a launcher flag.

## What to collect after a run

Attach the newest play log from `%LOCALAPPDATA%\victory\logs` and crash logs from `%LOCALAPPDATA%\VIctory\data\7952987A\crashes.log` (if present). Also record the Windows Committed value and Dedicated/Shared GPU memory at the moment of the crash.
