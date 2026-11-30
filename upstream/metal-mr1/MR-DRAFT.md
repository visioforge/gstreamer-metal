# DRAFT FOR ROMAN TO REWRITE

Notes for the upstream merge request and the two commit messages. Upstream's `AGENTS.md`
bans AI-written MR descriptions and commit messages, so this is raw material, not text to
paste. The commits carry only a subject line; write the bodies yourself.

## Patches

Against `main` at `53e883a` (gst-plugins-bad):

1. `0001-metal-Add-Metal-integration-library.patch` — `gst-libs/gst/metal`, the `metal`
   meson option, `tests/check/libs/metalmemory.m`, `objc_args` in the check test loop.
2. `0002-metal-Add-metalupload-and-metaldownload-elements.patch` — `sys/metal`,
   `tests/check/elements/metalupload.c`.

Apply with `git am` on a clean `main` checkout. Each commit builds and passes its tests alone.

## Title (idea)

metal: Add a Metal library and upload/download elements

## What it is, in plain words

- A small library, `gstreamer-metal-1.0`, like the d3d12 one, for macOS and iOS.
- `GstMetalDevice` wraps an `MTLDevice` and one `MTLCommandQueue`. Elements share it through
  `GstContext` (`gst.metal.device.handle`), the same way d3d12 shares its device:
  `gst_metal_handle_set_context()`, `gst_metal_handle_context_query()`,
  `gst_metal_ensure_element_data()`. No global singleton. Device picked by `registryID`.
- `GstMetalMemory` (`memory:MetalMemory`): one IOSurface per frame, one memory per plane, an
  `MTLTexture` made on that IOSurface plane. CPU map = `IOSurfaceLock`, GPU = the texture; same
  pixels, no copy, no `getBytes`/`replaceRegion`.
- The allocator registers with the `memory:IOSurface` hook in gst-plugins-base allocators
  (`gst_iosurface_memory_register_query_function`), so `gst_iosurface_memory_peek_surface()`
  works on Metal memory: vtenc and others can take the surface directly.
- GPU writes are tracked per memory: `gst_metal_memory_set_command_buffer()`. A CPU map waits for
  that command buffer only. No `waitUntilCompleted` on the GPU path.
- `GstMetalBufferPool` hands out these buffers with `GstVideoMeta` (strides follow Metal's
  alignment).
- Formats for now: BGRA, RGBA, NV12, I420.
- `metalupload` / `metaldownload`: system memory to Metal memory and back. `metalupload` proposes
  its IOSurface pool upstream only when the IOSurface layout equals the default `GstVideoInfo`
  layout for the caps (IOSurface rows are 128-byte aligned, so e.g. 1280 or 1920 wide frames
  qualify, 320 does not): a producer that ignores `GstVideoMeta` still writes correct frames.
  When upstream writes into it, the buffer is passed on as is (zero-copy). Otherwise one frame
  copy into the IOSurface. `metaldownload` maps the IOSurface.
- Texture storage is Shared. Managed (Intel Macs with a discrete GPU) is compiled only for a
  deployment target below macOS 27, where it is not deprecated; macOS 27 runs only on Apple
  Silicon. Checked: target 14.0 compiles the Managed branch, target 27.0 does not, 0 warnings
  for both.

## Tests (run on an Apple M4 Pro, macOS, Xcode SDK of macOS 27, upstream main build)

- `libs/metalmemory`: device by registry ID, pool layout for all 4 formats at an odd size
  (322x242: planes are planes of one IOSurface, texture is on that plane, stride*height = size),
  CPU write seen by the texture, GPU clear seen by a CPU map (map waits for the command buffer).
- `elements/metalupload`: `metalupload ! metaldownload` is bit-exact against the plain pipeline
  (4 formats), zero-copy upload at NV12 1280x720 (same buffer in and out), no pool offered at
  BGRA 322x242 (padded rows: upstream writes its own memory, the upload copies), one device for
  the whole pipeline (one `have-context` message).
- Both skip themselves on a machine without Metal (the plugin registers nothing there).
- Each test was proven to fail when the code it guards is broken: no wait in map, no zero-copy
  forwarding, no context query, wrong stride, wrong caps direction, pool offered without the
  layout check.
- `gst-launch-1.0 videotestsrc num-buffers=30 pattern=ball ! video/x-raw,format=X,width=1918,height=1078 ! metalupload ! "video/x-raw(memory:MetalMemory)" ! metaldownload ! ... ! filesink`
  is byte-identical to the same pipeline without the two elements for BGRA, RGBA, NV12, I420.
- Builds with 0 warnings; `-Dgst-plugins-bad:metal=disabled` builds too. `gst-indent` run on
  the `.c` files.

## Plan for the next MRs (MR2+)

1. `metalsink` — video sink on `CAMetalLayer` (macOS/iOS), takes Metal memory directly.
2. `metalconvertscale` — colour conversion and scaling in compute shaders, Metal memory in/out.
3. `metalcompositor` — compositor on Metal memory.
4. Effects (LUT, deinterlace, ...) as small filters on the same base.
5. Zero-copy download (wrap the IOSurface instead of copying) and a `device` property for
   picking a GPU.

## Open points to decide before submitting

- Only tested on Apple Silicon; the Intel (Managed storage) path and the iOS build are untested.
- No GObject introspection (`.gir`) for the library yet, as with d3d12 at the start.
- `docs/plugins/gst_plugins_cache.json` not updated: upstream's docs job runs on Linux, where the
  plugin is not built.
- Version tags say `Since: 1.30`.
- The check test `libs/metalmemory` runs with `CK_FORK=no`: Metal does not work in a child forked
  after Metal was used in the parent.
