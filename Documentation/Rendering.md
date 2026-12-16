# Decision: web pages are drawn in software

**Decision (2026-12-07):** keep the SHM (CPU) path as the only rendering path. Don't build an EGL/dma-buf path yet.

## How a frame gets to the screen

1. WebKit's web process renders the page and exports a `wl_shm_buffer` through WPEBackend-FDO.
2. `GSWebKitWPE` copies it into a new `NSBitmapImageRep`, swapping red and blue.
3. `WKWebView -drawRect:` draws that bitmap with AppKit.

Every frame is the whole view, however little of the page changed. There is no other path to fall back from or to, so nothing depends on a GPU.

## What was measured

One 5-second sample of each case on a 6-core VM with a QXL virtual display, no `/dev/dri` render node, under Xvfb. CPU is the percentage of one core.

| Page area | Page | Frames/s | Demo (copy + draw) | Web process | Xvfb |
|---|---|---|---|---|---|
| 784x492 | not changing | 0 | 3 | 0 | 0 |
| 784x492 | 60x60 box fading | 62 | 9 | 29 | 3 |
| 784x492 | whole page fading | 62 | 9 | 38 | 4 |
| 1184x692 | not changing | 0 | 3 | 0 | 0 |
| 1184x692 | 60x60 box fading | 62 | 12 | 51 | 6 |
| 1184x692 | whole page fading | 62 | 14 | 85 | 8 |

Frames are `requestAnimationFrame` callbacks, and the rate includes a little time spent reading the counter.

- Both sizes hold 60 frames a second. The web process does most of the work, in software; our copy and draw is the smaller part.
- At the larger size the web process is close to a full core, so bigger windows may drop frames. That was not measured.
- A still page costs 3% of a core, probably the 60 Hz GLib pump.

Not measured: any GPU path, video, a real display, HiDPI.

## What a GPU path needs

- A machine with a GPU and a DRM render node, to build and measure it on.
- An EGL display for `wpe_fdo_initialize_for_egl_display` and `wpe_view_backend_exportable_fdo_egl_create`. The installed WPEBackend-FDO exports both.
- A way for AppKit to draw a GPU buffer inside a view. `-drawRect:` takes CPU bitmaps, so without this each frame must be read back from the GPU, which gives up part of the gain.
- A choice made at run time that falls back to SHM whenever EGL setup fails.

## Look at this again when

someone needs video or large animated pages on a machine with a GPU. Measure the table above there first: if the web process still dominates, GPU rendering with read-back may be worth it even without the AppKit work.
