# Podcast
* written in [Zig](https://ziglang.org/) version 0.17.1
* GUI in [dvui](https://github.com/david-vanderson/dvui)
* backend is SDL3
* Zig build of [ffmpeg](https://github.com/allyourcodebase/ffmpeg)
* state in [sqlite](https://github.com/vrischmann/zig-sqlite)

![screenshot](/screenshot.png?raw=true)

## Status

You can add an RSS feed url, download episodes, and play them, including changing playback speed and seeking.

Todo:
* better UI layout
* implement hiding episodes (db already has flag, but not used)
* delete downloaded episodes when deleting a podcast
* mpris integration so we can respond to headset button presses
* searching for podcasts

Build for Furios FLX1 with:
`zig build -Dtarget=aarch64-linux.5.10...4.19.325-gnu.2.43 -Dcpu=cortex_a78 -Doptimize=ReleaseFast`

