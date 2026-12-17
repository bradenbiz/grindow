# Replay trackpad gestures and scrolling

From the repo root on a Mac, run `swift test --jobs 1 --filter TouchReplayTests`.
Replay uses Grindow’s input pipeline and in-memory scroll events. It never
posts events, switches Spaces or needs a running app.

The fixtures in `Synthetic/` are hand-authored. `fast-return` swipes up then
down, lifts unevenly and carries 744 points of scroll into momentum. Only the
two zero-motion end events should pass. `swipe-then-scroll` checks that a new
two-finger scroll passes immediately in either arrival order. Only the separate
physical test skips when no local recordings exist.

## Optional physical recording

```sh
swift Scripts/record-touches.swift --help
swift Scripts/record-touches.swift fast-return
swift Scripts/record-touches.swift swipe-then-scroll
```

Run one scenario at a time. **Live gestures still affect macOS and Grindow.**
Enter starts a five-second listen-only session. Follow the printed gesture
and let momentum finish. The tap closes before the save prompt. Only `y`
writes or replaces the Git-ignored `Local/<scenario>.json`. Replay picks it up
automatically. Keep physical files local.

Each JSON file has a scenario and ordered frames. Time `t` is seconds since
the first callback, with array order breaking ties. A frame holds either
normalized pad contacts with local IDs, began count and lift status, or
scroll point deltas, phase, momentum and continuous, hardware and zoom flags.
Legacy touch-only JSON files here still work. No keys, pointer locations,
app contents, process IDs or wall-clock timestamps are saved.
