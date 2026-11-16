# Technical notes

The port runs on Linux (x86-64, Vulkan) and macOS (Apple Silicon, Metal). The
sections up to *Adaptive 60/30* were written while the port was Linux-only:
their findings about the game, the lift and the runtime hold on both systems,
but the `VK_*` switches, the gdb and `/proc` recipes and the fps figures in
them are the Linux/Vulkan build's. Everything specific to the Mac (the Metal
backend's side of each feature, timers, thread priority, arm64 code, how to
measure) is in [macOS / Metal](#macos--metal-2026-11-13) at the end.

## EBOOT.elf (BCES-00129 01.00), first pass with ps3recomp v0.18.0

- PPU ELF64 big-endian, stripped, 2 load segments:
  text `0x10000` (filesz `0x1018ac8`), data `0x1030000` (filesz `0x2066c4`, memsz `0x4206a8`).
- Entry OPD `0x107b8d8` → code `0x10230`, TOC `0x109fbf0`.
- OPD table: 14,437 entries; `ppu_loader.py` finds **11,722 functions**.
- Imports: cellSpurs (39), sysPrxForUser (30), cellSysutil (29), sceNp2 (25),
  sys_net (25), cellGcmSys (25), sys_io (22), cellFont (16), sys_fs (15),
  cellVoice (13), sceNpTrophy (11), cellAudio (11), plus smaller modules.
- `extract_spu_images.py`: **26 embedded SPU ELF images** (927 KB),
  offsets `0x00F5A500` through `0x01115280`.

Generated files: `work/out/EBOOT.{functions,image,loader,imports}.json`,
`work/out/spu/`. Regenerate any time; they are not committed.

## Boot bring-up log (2026-11-04)

Each step below was a hard stop at boot, in order. Toolkit fixes live in
`work/patches/ps3recomp.patch` (regenerate with `scripts/make_patch.sh`).

1. **Audio output check** — "CAN'T FIND A SUPPORTED AUDIO RESOLUTION". The
   toolkit's `CellAudioOutSoundMode` was 4 bytes (real: 8, ends in a u32
   speaker layout), `CellAudioOutDeviceInfo` lacked its u16 latency, and
   `CellAudioOutState.soundMode` sat at +8 (real: +12). Fixed in
   `libs/misc/cellAvconfExt.[ch]`; GetState/GetConfiguration now report the
   mode the game configured (it configures 7.1 and then checks).
2. **malloc fails -> exit(1)** — fast-path HLE imports (lwmutex lock/unlock)
   returned before the import-stub TOC save to `0x28(r1)`; the caller's
   `ld r2,0x28(r1)` then loaded 0 and the CRT heap init read through a null
   TOC. Fixed in `runtime/ppu/ppu_hle.cpp` (save before the fast form).
3. **`/ms2.psarc` missing** — the dump split it into `ms2.psarc.666xx`;
   join them (docs/REQUIRED_FILES.md).
4. **FIOS loader deadlock** — `_cellSpursLFQueuePushBody` was not
   implemented, so the PPU's decompression requests never reached the SPU
   zlib task. Ported the Apocalypse port's LFQueue push + layout.
5. **Second deadlock, same queue** — the push woke the wrong taskset (every
   taskset had workload id 0; waiter ids are `(wid << 8) | task`). Each
   taskset now gets its own wid (8 + index per SPURS instance) written to
   the taskset and to the task's LS `0x1DC` (wklCurrentId).
6. **WWS policy module** at EA `0xFFCC80` (0x2D00 bytes, fp
   `0x093FC7EE6C9F7E84`) lifted as image 2 (work/tools/lift_spu.sh).

Now: Vulkan frames show the loading spinner; the main thread then loops
forever inside `func_00584C20` (under investigation). cellFont is missing
GetCharGlyphMetrics / GetKerning / InitLibraryFreeTypeWithRevision.

Useful switches: `PS3_HLE_TRACE=<n>`, `PS3_HLE_TOP=<secs>`, `PS3_SCTRACE=1`,
`SPURS_LFQ_LOG=1`, `PS3RECOMP_VK_DUMP=<file.ppm>` + `PS3RECOMP_VK_DUMP_EVERY=<n>`.
gdb: `gdb -p $(pgrep -x PacificRiftReco)`; lifted functions take the
`ppu_context*` in `$rdi`, `gpr[i] = ((unsigned long*)$rdi)[i]`, guest memory
at `(*(unsigned char**)&vm_base)+ea`.

## In-race rendering (2026-11-04)

- **Missing scene geometry**: the game fetches cellGcmGetOffsetTable at boot,
  maps its SPU command-list buffers (0x17100000 / 0x17500000) later, and turns
  list EAs into IO offsets through `ioAddress[ea >> 20]` itself. The guest copy
  of the table was published only by the GetOffsetTable call, so it read 0xFFFF
  and every CALL into an SPU-built draw list became 0xFFFFFFFF, which the walker
  skips. Fixed in `libs/video/cellGcmSys.c`: map and unmap now update the
  published copy as well. Draws per race frame went from about 55 to 1000-2900.
- **Noise**: the RSX fragment registers R[n] and H[2n]/H[2n+1] share storage. The
  velocity pass writes h0.xy and then does UP4UB r0.x. The decompiler kept the
  two files apart, so the velocity buffer came out as random bytes and the
  motion blur smeared them across the frame. Fixed in
  `libs/video/rsx_fp_decompiler.c` (alias sync for registers that cross files).
- **Overexposure**: the PPU exposure code (`func_004C3778`) samples the 16x16
  FP16 luminance target directly from local memory (EA 0xC7EBA600 + sample
  offsets). The engine kept the pixels on the GPU, so the code read zeros and
  drove the exposure (VP c[33].x, also the loading screen's c[59].w) to about
  35. Fixed in `libs/video/rsx_draw_engine.c` (`eng_small_targets_to_guest`):
  colour targets of at most `PS3RECOMP_ENG_SMALL_WRITEBACK` pixels (default
  1024) that were rendered in the frame are stored to guest memory at present.
  c[33].x now settles around 0.76.
- **Right/bottom smear**: the game scales its 3D resolution with load (1270x714
  down to about 725x408 while racing). It renders into the top-left corner of
  full-size targets and samples them as textures of the rendered size, at the
  target's pitch. The engine viewed the whole host target, so the image came
  out stretched, with the unrendered margins smeared across it. Fixed in
  `libs/video/rsx_draw_engine.c` (`eng_surface_corner`) together with a new
  optional backend hook `color_snapshot_rect`, implemented for Vulkan: a
  pitch-matched linear texture smaller than its surface samples a copy of that
  corner.
- Still open: the first race's loading screen still whites out over time, even
  with the exposure fix. The pause menu in a race now looks right.
- Diagnostics: `RSX_ENGINE_PASS_DUMP_TRIGGER=<file>` (start or re-arm a pass dump
  by creating the file), `RSX_ENGINE_DROP_LOG=1` (draw drop reasons),
  `RSX_CONST_LOG=33,33` (exposure constant uploads), `GCM_WORD_STATS=10`
  (call/ret counts in the FIFO).

## Resolution scale and FSR 1 upscaling (2026-11-07)

Player settings (`user/settings.ini`, written by the F1 menu's Video page; read by windowed runs only, and an environment variable already set wins):

    [video]
    scale = 1|2|3          ; PS3RECOMP_RES_SCALE: 720p / 1440p / 4K render targets (restart)
    upscaler = off|fsr     ; PS3RECOMP_FSR=1: AMD FSR 1 to the window's size (live)
    fsr_sharpness = 0.80   ; PS3RECOMP_FSR_SHARPNESS, 0..1, 1 sharpest (live)
    fps = 30|60            ; PS3RECOMP_FPS=60 (port_patches.cpp; restart)

- **Render scale** (`PS3RECOMP_RES_SCALE=N`, 1..4, engine path only; the approach is the Apocalypse port's `vk_res_scale`, hand-ported to this backend). Every colour and depth target the engine creates is N times its guest size. The engine still speaks guest pixels everywhere; `rsx_vulkan_backend.c` scales at the edges:
  - viewport, scissor, clear rectangles, snapshot extents (colour, corner, depth), and the depth-bias slope (times N, since depth changes 1/N as much per pixel);
  - uploads (target seed, NV3089 writes) go through a guest-size staging image and are blown up with a nearest blit;
  - readbacks (2D transfers, small-target exposure writeback, depth to guest) are shrunk on the GPU first: nearest for RGBA8 (may be packed data), linear for RGBA16F, nearest depth blit (CPU decimation if the depth format cannot blit);
  - the present blits the flipped surface into a full-size frame image (`frame`, N x 1280x720), which the window and the frame dump take.
  - WPOS: the GPU hands fragment programs image pixels. `rsx_fp_apply_wpos_scale` (rsx_fp_decompiler.c) inserts `input.position.xy *= fp_alpha.w` with fp_alpha.w = 1/N (new optional hook `rsx_draw_backend.res_scale`). Full-screen passes that build UVs from WPOS still sample at image resolution.
  - Textures stay at guest size.
- **FSR 1** (`PS3RECOMP_FSR=1`): EASU then RCAS as two compute passes on the present's command buffer, from the frame into an output the size of the swapchain (offscreen: `PS3RECOMP_FSR_OUT=<w>x<h>`, default 2x the frame). Skipped when the output is no larger than the frame. The shader math is AMD's unchanged `ffx_fsr1.h`/`ffx_a.h` (v1.20210629, MIT, `libs/video/vulkan/fsr1/LICENSE.txt`); `vulkan/rsx_vk_fsr.comp` is compiled to the committed `rsx_vk_fsr_{easu,rcas}.spv.h` with glslangValidator (command in its header), like the fallback shaders. The CPU constants come from AMD's `FsrEasuCon`/`FsrRcasCon` built with `A_CPU` (`rsx_vk_fsr1.c`). DLSS 2 and FSR 2/3 are temporal; they need motion vectors and a jittered projection, which this game does not produce.
- The present now copies only the centre pixel to the host unless a frame dump is due that frame (the full copy at 4K was 33 MB a frame).
- Verified (work/inst/ressh/, Kanaloa Bay Free-Play): scales 1, 2 and 3 render the same scene with matching exposure, shadows, motion blur and HUD. The flyover, crash replay, intro FMV and menus (to_race.sh passes) also render at 2x/3x. FSR 1 works at 1x to 4K and at 2x to 4K, and is visibly sharper than the bilinear stretch. fps not yet measured on a quiet machine.
- Known gaps: a shadow lookup with unnormalised coordinates (`rsx_fp_decompiler.c` _rsx_shadow, GetDimensions) would divide guest texel coordinates by the scaled size. Not seen in this game. Guest-memory round trips (readback then re-upload) come back at guest resolution, nearest-upscaled.

## Parallel test instances

`INST=<name> work/run.sh` runs an isolated, offscreen instance. Each one gets its own:
- log: `work/inst/<name>/run.log`
- pad file: `work/inst/<name>/pad.txt`
- frame dump: `work/inst/<name>/frame.ppm`, written every 30 frames
- save directory: `work/inst/<name>/hdd0`, copied from `hdd0` on first use

Audio goes to the SDL dummy driver unless `INST_AUDIO=1`. `BIN` defaults to `work/port/build-<name>/` if that build exists, so you can A/B builds or env switches side by side:

    BUILD_DIR=work/port/build-exp JOBS=8 scripts/build.sh
    TIMEOUT=120 INST=exp  work/run.sh >/dev/null &
    TIMEOUT=120 INST=base BIN=work/port/build/PacificRiftRecomp work/run.sh >/dev/null &
    INST=exp work/tools/pad.sh cross 3      # -> work/inst/exp/now.png

PAD_FILE holds (`libs/input/cellPad.c`): a line `<mask> [reports]` presses the mask for that many pad reports (default 40), and the file is read again only after the hold has run out. A long hold such as `0x0200 100000` therefore swallows every later press for about half an hour, and a `0` mask is not a release. To keep a button held while still being able to send menu input, rewrite a short hold periodically (`echo "0x0200 300" > pad.txt` every ~4 s) and let the last one drain (~5 s) before the next press. `work/tools/finish_race.sh` does this. It is also why the post-race replay can look hung: START brings back the results, X continues, and Retry Race / Quit Race appears a few seconds later.

`perf` isn't installed. As a sampling profiler, run gdb `thread apply all bt 1` in a loop and count the top frames.

On macOS the same instances work (`work/run.sh` maps the dump and offscreen switches onto the Metal backend's). The process is named `PacificRiftRecomp` there, not cut to 15 characters; `work/tools/lib.sh` finds and kills instances on both systems. Saves go to `gamedata/dev_hdd0` under the repository root and are shared by every instance. The profiler is `/usr/bin/sample <pid> 4 1`.

## Performance

- The lifted SPU sources must be built with `-msse4.1` (work/port/CMakeLists.txt). Without it, `spu_helpers.h` falls back to the byte-loop `spu_shufb` called out of line. That was the top hotspot of the Bink decode threads and made the FMV stutter.
- Game speed (fixed 2026-11-06): races ran 2.05x too fast (race timer 37.1 s over 18.1 s of wall time).
  - Cause: the game paces itself at 30 fps. Its VBlankHandler (func_00522448) releases a GCM label once the vblank counter reaches the threshold at 0x011478BC (TOC-0x6A38). The RSX does an NV406E SEMAPHORE_ACQUIRE on that label before each flip. ps3recomp treats ACQUIRE as a no-op unless GCM_SEMA_ACQUIRE=1, so we flipped on every vblank (59.6/s).
  - Fix: main.cpp defaults GCM_SEMA_ACQUIRE=1 with GCM_SEMA_ACQUIRE_MS=250. The race timer now matches the wall clock and races hold 30 fps.
  - Every fps figure from before this fix (full about 65, pack about 57.6) is double-speed and vblank-capped, so it doesn't compare with current numbers.
  - No native 60 fps mode: PPU_POKE=011478BC:1 (threshold 1) gives about 55 fps, but the race timer runs 1.7-1.8x fast. The simulation steps a fixed 1/30 s per frame; the EBOOT has 38 f32 1/30 constants. A correct-speed 60 fps would need a timestep patch.
- 60 fps mode (`PS3RECOMP_FPS=60`, opt-in):
  - The game clock (f32 at 0x012FD140) advances by the frame timer's fixed step: n * 1e6 / 60 us, with n = vblanks per frame from SetInterval (func_00435D18, timer+0x18). The game asks for n = 2. The vblank gate's threshold (0x011478BC) is copied from the same field each frame.
  - work/tools/patch_lift.py (run by scripts/lift.sh) splices a call to port_timer_interval (work/port/port_patches.cpp) into func_00435D18. With PS3RECOMP_FPS=60 it turns 2 into 1, giving a 1/60 s step and a flip allowed every vblank.
  - Verified: the clock gains exactly 1/60 per flip. Without the hook, threshold 1 alone ran the race 1.75x fast. Expected fps is the old uncapped figure (about 65 full, about 58 pack on a quiet machine).
- SPU lift: work/tools/lift_spu.py passes `--const-bi` by default (SPU_LIFT_EXTRA overrides). Constant-target indirect branches become direct calls; measured +1.6 fps with the pack in view (idea credited to the Apocalypse lifter).

## Audio (2026-11-04)

- **Port 0 (MultiStream) was silent**: the MultiStream core (lifted taskset task,
  SPURS instance "Multistream") calls its DSP plugins at LS addresses it picks
  at run time. The toolkit ended the task on the first such call ("branched into
  unlifted LS 0x38790 ... ending the job"), so the PPU update thread waited on
  the core's event flag forever after the first ~32 updates. main.cpp now sets
  `SPU_INTERP_UNLIFTED=1` (`=0` restores the stop), and the interpreter stops at
  the call's link register so the lifted caller does not run its own code twice.
- **Speed**: interpreted, the plugins ran MultiStream at about 20% of real time.
  work/tools/lift_ms_dsp.py (run by lift_spu.py) lifts mstream_dsp_filter
  (LS 0x38700), mstream_dsp_i3dl2 (0x35E80) and dev_flash flashMP3.pic (0x19780)
  at those bases. They are registered with `spu_overlay_register_pinned` and
  dispatched only when local store holds the same .text bytes. A plugin loaded
  anywhere else is interpreted (the race loads one at 0x37080; it is cold).
  Port 0 now gets 1.53 MB/s, which is real time.
- The Linux mix loop is paced like the Windows one: device room via SDL (4
  blocks queued), CLOCK_MONOTONIC without a device. A peak limiter sits ahead
  of the clip, because the 7.1 fold-down overshoots full scale. `AUDIO_LIMITER=0` turns it off.
- Diagnostics: `AUDIO_PEAK=1`, `AUDIO_RATE=1`, `AUDIO_WAV=<file>` (raw f32le
  stereo 48 kHz), `PS3_MUTE=1`, `SPU_DMA_RANGE=58000000-58200000` (port 0
  PUT bytes per second, total and non-zero), `SPU_INTERP_STATS=<s>`.
- The lifted SPU sources build at `-O2 -march=${PORT_SPU_ARCH}` (default `x86-64-v3`, cache vars `PORT_SPU_ARCH` and `PORT_SPU_OPT`). Under `__AVX2__`, `spu_helpers.h` uses vector fa/fm/fma. `spu_context.h` reads and writes LS quadwords with a single pshufb under SSSE3 (`SPU_LS_NO_SSSE3` restores the old form). Together they cut the Bink video task from 44 to about 32 cpu-ms per frame. `-O3` was slower.
- The intro FMV is bound by the Bink video SPU task (taskset 0x0135D080, image b34579b4) on one host thread. Its decode capacity is only about 1.0-1.4x real time. Once it falls behind, the game decodes several frames per present and drops to 8-15 presents/s.
- The Bink task used to lose wakeups in `spu_taskset_wait_signal` (`runtime/spu/spu_workload.c`). An EventFlagSet that landed between the latch check and the park was latched and never consumed, and the bit test-then-clear could swallow a second Set. Both paths are fixed.
- `sys_lwcond_signal*` now wake `sys_lwcond_wait` immediately (`runtime/ppu/ppu_sysprx.cpp`). It used to be a bare Sleep(1); `PS3_LWCOND_SLEEP=1` restores that.
- Frame clock (`work/port/main.cpp`): vblank runs at 59.94 Hz on CLOCK_MONOTONIC, with a loop poll of at most 1 ms. It used to be 62.5 Hz with Sleep(4). Knobs: `PS3RECOMP_VBLANK_HZ`, `PS3RECOMP_CLOCK_POLL_US`.
- Since 2026-11-09 the vblank beat has a thread of its own (`vblank_clock`; `PS3RECOMP_VBLANK_THREAD=0` restores the old tick from frame_clock's loop). frame_clock also drains the FIFO, and in a 60 fps race one drain pass takes ~9.5 ms (p99 13.6). A beat due during a pass fired when the pass ended, so vblank intervals spread over 12-26 ms. The RSX waits on a label the game's vblank handler releases, so every late beat made a late frame. Now intervals are 16.7 ms and 60 fps mode holds 60 fps through the race's opening seconds. It still dips in the crash: SPU job image c9 adds ~1.1 s/s of job time, and main waits ~7.5 ms/frame on JobBatchHandler. PS3_FTRACE logs the beat as kind 22 and the guest vblank handler as kind 23.
- 60 fps mode can keep game speed when a frame misses (opt-in since 2026-11-11, `PS3RECOMP_DT_MAX=2`; `port_frame_dt`, spliced into func_008CF1C0 by patch_lift.py). func_008CF1C0 runs once a frame with the frame step in f1: 1/60, or 1/20 of that in the crash camera's slow motion, which is the game's own scaling. f1 goes to the game clock and the world update, and the slow motion shows physics follows it. A frame that took two vblanks (cellGcm_vblank_ticks) gets twice the step, which is the 30 fps step the game ships with. Measured: 600 frames with 79 stretched took 11.3 s, and the game advanced 679/60 = 11.3 s. `PS3RECOMP_DT_MAX` is the most vblanks made up (default 2; 1 turns it off). `PS3RECOMP_DT_LOG=1` logs it.
- 60 fps mode: chase camera shake. func_0037FB68(camera, vehicle) steps the shake springs once per call and never reads the frame time. CHASE_SHAKE_* in ms2.psarc data/camera_config_files/chase_cameras/*.txt are per-step max acceleration and damping, and the camera object holds them at +0x230..+0x280. At 60 fps the shake took twice as many steps per second, and the picture shook hard over rough ground, at the same moments as rumble. `port_shake_skip` (patch_lift.py) runs it once per two vblanks per camera, the 30 fps cadence (measured: 309 of 600 calls step). `PS3RECOMP_SHAKE_60=1` restores the per-frame step. Found with a gdb read watchpoint on the damping field (`PS3RECOMP_PTRACE_ANY=1` lets gdb -p attach despite Yama ptrace_scope 1). The jolt shake on bumps and landings (also when the pad rumbles) is another one. evo::camerasystem::Shake's update (func_0042E3F0, vtable 0x0103EB48 slot 2) draws fresh offsets from the game RNG (func_00439820 -> func_00439678, an 8-byte TEA state at *(TOC+0x7448)) on every call. In 60 fps mode, `port_camshake_enter/port_camshake_rand` make a shake replay, within one 30 Hz tick, the draws it made at the tick's first update. Each draw is recomputed from the recorded RNG state on a scratch copy below r1, so the game RNG is untouched. Measured: 6105 of 13497 draws replayed. `PS3RECOMP_SHAKE_60=1` turns both shake fixes off; `PS3RECOMP_DT_LOG=1` logs [camshake]/[shake] counts. Other per-frame-tuned code may exist: look for the same pattern if something else looks too fast at 60.
- Frame-time catch-up (`PS3RECOMP_DT_MAX`) is off by default since 2026-11-11 (default 1, was 2). Below 60 the made-up step lands a frame late (measured on a recording: the long frame moved 0.69x its share, the next 1.36-1.46x), so the car lurched back and forth along the road, and the physics alternated 1/60 and 1/30 steps; the player saw riders thrown off the bike. With every frame 1/60 s the player reports no shaking; the cost is slow motion while below 60. A real fix would run the game update twice with 1/60 for a two-vblank frame, or hold 60.
- Camera shake is off by default since 2026-11-10, at both frame rates (the player asked for a steady camera; `PS3RECOMP_CAMERA_SHAKE=1` keeps the game's shake and the 60 fps fixes above). Chase shake: port_shake_skip zeroes x/y/z of CHASE_SHAKE_SLOW_AMOUNT (+0x230) and CHASE_SHAKE_FAST_AMOUNT (+0x260) in the camera object on every call (offsets read from a running race: 2 2 1 and 7 20 5, as in buggy00's config), so the springs rest. camerasystem::Shake: each draw r becomes the offset 2r - c, c = the float at TOC+0x7010, so port_camshake_rand returns c/2 (no offset) after running the real draw, which leaves the game RNG's sequence as it was.
- The remaining 60 fps dips are in the crash camera's slow motion. Its SPU physics jobs fill all 6 job lanes for ~23 ms of a 44 ms frame. Profile: ~80% lifted job code, spread over many modules, and ~15-20% runtime overhead. The lifted SPU code keeps every register in ctx->gpr. Each spu_ls_write128 goes through a byte pointer, so the compiler reloads ctx->ls and the operands after every LS store. Tried and dropped (2026-11-09): a post-pass that made registers C locals and spilled/reloaded all of them around every statement taking ctx. Jobs ran ~2x slower (spills at every call, and register pressure in large functions). Applied to every image, it also stalled the intro. A real fix needs liveness and dirty tracking in the lifter's code generator.
- `PS3RECOMP_FLIPLOG=<file>` logs one µs timestamp per presented guest frame; `work/tools/fliplog.py <file> [start_s] [secs]` turns it into fps and interval percentiles.
- Race and flyover: `VK_DRAW_BATCH` is now on by default (`work/port/main.cpp`; `VK_DRAW_BATCH=0` turns it off). Without it every engine draw is a submit plus fence wait and the race ran at 1-3 fps. With it the race runs at 7-9 fps and the flyover at 12-20 fps. Batches are double-buffered (`VK_EB_ASYNC`, default on), and colour snapshots join the batch. `VK_SUBMIT_STATS=1` prints fence-wait time per call site; `VK_EB_OFF=<mask>` keeps clears (1), uploads (2), depth snapshots (4), draws (8) or colour snapshots (16) out of the batch.
- Race bottleneck, from PS3_FTRACE: the RSX FIFO drain is busy for about 130 of every 132 ms. About 20% of that is fence waits: 2-3 guest-reference flushes per frame (surfaces read back for format-reinterpreting textures and depth-to-guest) plus each draw's own render pass and full barrier on the GPU. The rest is walker CPU: driver command recording, vertex fetch/remap, texture decode/hash, and SPIR-V optimisation for new shaders. Main busy-spins in func_0050C818 waiting for SPU job counters.
- Render-pass merging (`VK_EB_MERGE`, default on): consecutive batched draws into the same framebuffer share a render pass, with a full barrier only on a sampling or attachment hazard. Race 6.8 -> 10.3 fps. `SPU_MFC_LOOKUP_CACHE=1` is defaulted in `main.cpp` (the toolkit's opt-in mfc_for memo): race 8.4 -> 10.6 fps.
- Race frame (about 65-75 ms at HEAD) is a latency chain: main computes about 20 ms, kicks SPU jobs, then waits about 30 ms for them. The SPU jobs run serially because each WWS job list (Wws_Job EvoHigh/EvoDefault/no name/LibMP3) was added with maxContention 1 (attribute +0x24); that is the game's own setting, and SPURS runs them the same way on hardware. More host threads cannot help. The hot job module is jobmod_67757f5f e2490 (func_4F80), so faster lifted job code is the lever.
- Main's job wait (func_004B63F0 at lr 0x0094CCA8 under func_0094CC80, a spinlock with a 250 us usleep back-off) waits for **JobBatchHandler**, not for an SPU flag. func_0094CC80(obj) takes and drops the locks at obj+0xC and obj+8, i.e. waits until both are free. The PPU thread JobBatchHandler (loop func_004AF670) holds obj+0xC while a batch is in flight and releases it (func_004AAF10 -> func_0094CBD8(obj, 0) -> func_004B63E0, a plain store; a gdb watchpoint sees it) in the pass after the batch's SPU jobs finish. The same passes submit the next batches (cellSpursReadyCountStore). Between passes it sleeps usleep(200) at lr 0x004AF6D0, ~250 us on Linux, so the poll period was on the critical path twice per batch. **Default `PS3_USLEEP_CAP=4af6d0:50`** (`work/port/main.cpp`, sys_timer.c): race ~51 -> ~59 fps with 6 lanes / maxcont 6, and main, FIFO and job CPU per frame all drop. Measured worse: `PS3_USLEEP_LOCKWAIT=94cca8:29` on top (main spins, ~53 fps), `PS3_USLEEP_WAKE=4af6d0` (the poll waits for a policy-module run that did work, 200 us timeout: ~54.5 fps; the pass also serves new requests from main, which no job completion signals), `PS3_USLEEP_PASSWAKE=94cca8:4af6d0` (main's back-off ends when JobBatchHandler reaches its next usleep: no gain over the cap), and a 20 us cap (falls under `PS3_USLEEP_SPIN_MAX`, noisier, no better). LOCKWAIT, WAKE and PASSWAKE stay opt-in.
- PPU stwcx./stdcx. commits now call the SPU line-commit hook (`ppu_loader.cpp`), so a PPU atomic on a SPURS request line wakes the coordinator at once instead of on its next 1 ms pass (`PPU_STWCX_KICK=0` turns it off). Race 13.0 -> 14.5 fps in one A/B, within noise. Polling the coordinator faster (100-200 us) made things much worse.
- SPU job worker in the race: the main WWS job list's policy module runs about 84% of wall time (`SPURS_DISPATCH_STATS=1`: about 3200 runs/s, 0.26 ms each, 0.05 ms gaps). Thread CPU splits as lifted job code about 65% (jobmod 67757f5f / 36bf670e / db10221f / 48b4ef08 ...), DMA memcpy about 13%, condvar traffic about 8% (cut by the coordinator's own condvar `kwake` in cellSpurs.c), and indirect dispatch about 6%. `SPU_FLOAT_RZ=1`, capping JobBatchHandler's poll (`PS3_USLEEP_CAP`), `PS3_USLEEP_LOCKWAIT` and the stwcx kick all measured neutral on race fps while the job lists ran serially; with the lists widened the poll cap is +15% (see the JobBatchHandler bullet).
- `work/tools/to_race.sh`: INST=<name>, drives a running instance to a Free-Play race with frame-dump checks.
- **Deviation from hardware: `SPURS_HOST_SPUS=6`** (default in `work/port/main.cpp`, `spurs_host_lanes` in `ps3recomp/libs/spurs/cellSpurs.c`). The game's 5-SPU SPURS instance gets 6 host policy-module lanes while the guest still sees nSpus=5; instances created with fewer than 5 SPUs (the game's 1-SPU one) keep their own count. 6 is the ceiling: the WWS job manager keeps a halfword per SPU at byte 4+2*spuNum of a quadword in the job list's atomic line (job claim at LS 0x2418 and the update at 0x343C), so a 7th SPU would overwrite the list's counters. Together with `SPURS_MAXCONT_MIN=6` (below, was 3): race 42.7 -> 51.4 fps, main's job wait 9.1 -> 6.0 ms/frame. Soak: two 9-minute race sessions (crash replays, respawns, laps 1-2), menus and the intro FMV clean at 55-61 fps. **`SPURS_HOST_SPUS=5 SPURS_MAXCONT_MIN=1`** restores hardware behaviour.
- Tried and dropped: reporting the 6 host lanes to the game (cellSpursGetInfo, its only SPU-count query, called 4 times at setup) does not change Havok's split. It still runs 5 tasks per physics phase (images 667/574/18 and 2x5 of 863), so the split comes from game-side taskset configuration, not the reported count.
- **Deviation from hardware: `SPURS_MAXCONT_MIN` (now 6, was 3)** (default in `work/port/main.cpp`, implemented in `ps3recomp/libs/spurs/cellSpurs.c` at AddWorkload). The game adds its three WWS job lists (Wws_Job, EvoDefault, EvoHigh) with maxContention=1 and never raises it, so on hardware each list runs on one SPU and all race jobs run serially. The override lets each list run on up to 3 virtual SPUs. The WWS job manager claims jobs atomically and orders them with its own barrier commands, which is what makes this work. Race 7.85 -> 13.45 fps (in-game race clock 7.93 s vs 14.43 s over the same wall time); 4 and 5 gave no more (13.75 vs 13.30). A 3-minute race soak (lap 0 to 2) was stable with correct visuals. If a job pair relied on implicit serial order, it would show as rare glitches or physics oddities. **`SPURS_MAXCONT_MIN=1` turns it off**; use it before blaming a glitch on anything else, and don't compare hang hunts across builds with and without it.
- `SPU_FLOAT_RZ=1` (default in main.cpp; ported from the toolkit's arm64-only mode to x86 in `ps3recomp/runtime/spu/spu_helpers.h` and `spu_channels.c`): SPU code runs with MXCSR at round toward zero, FTZ and DAZ, so fa/fm/fma are one native SSE op plus a range check instead of the exact widen-to-double emulation. Bit-identical: `test_spu_float_exact.c` passes all 447M lanes under the mode. Helpers test a thread-local flag set with MXCSR (a per-op stmxcsr cost about 4 ns). Race job CPU per frame dropped about 19%, and race fps rose 6-15% in same-binary A/Bs. `SPU_FLOAT_RZ=0` restores the exact forms.
- Vulkan backend, FIFO-thread costs (env switches, all default on, set to 0 to turn off):
  - `VK_EB_DEFER` defers destroying images/buffers/framebuffers until their batch's fence signals. Destroying them used to flush and wait.
  - `VK_IMG_POOL` recycles colour targets and depth-snapshot textures, and the snapshot pool grew to 64 entries with LRU eviction.
  - `VK_UBO_REUSE` lets a draw with no new constants reuse the previous UBO slice.
  - `VK_DSET_REUSE` reuses the descriptor set and skips redundant dynamic state between merged draws.
  - `VK_PRESENT_PIPELINE`: present submits without waiting, and the frame's completion moves to the next present (one frame of latency).
  - `VK_BE_PROFILE=1` prints the CPU time per engine hook every 2 s. New optional hooks `readback_async`/`readback_fetch` exist for the small-target writeback.
  - Race: about 33-36 fps, with the FIFO thread at about 52% CPU and about 40% waiting on the GPU (the per-frame small-target sync).
- The game ignores SIGINT. Stop test instances with SIGKILL, or they keep running and steal each other's pad-file presses.

## Profiling a thread

`work/tools/tsample` samples one thread's user-space IP at a fixed rate
(perf_event_open task clock, works unprivileged) and `tsym.py` turns the
samples into a per-function histogram against the executable. See its
README. A solo race profile of the main thread (2026-11-05): 53% lifted game
code (incl. 7% job-counter spin), 15% out-of-line VMX float helpers, 4% PPU
store coherence, 3% indirect-call dispatch, 2.4% HLE/syscalls.

### Road to 60 fps (status 2026-11-05)

Standard measurement: `work/tools/bench.sh` (10 s of pack racing from 2 s after GO, solo).
Current tree: ~35-38 fps in the pack (p50 ~27 ms). Per-frame CPU: FIFO/RSX ~19-22 ms
(the gate), main ~14.5, each of the 3 SPURS job workers ~12-15, MultiStream ~9-11.
Heavy frames issue ~3500-5500 draws; the FIFO thread costs ~6 us per draw.

Remaining structural steps (each multi-day):
1. Asynchronous backend proxy: wrap `rsx_draw_backend` so void calls (bind_*, draw,
   clear_*, present, release) are queued with copied payloads and recorded on a second
   thread. Handle-returning calls (surface_view ~80/frame, snapshots, texture/target
   create) must not drain the queue: allocate handles proxy-side and let the recorder
   bind them later. Removes ~8-10 ms/frame (backend draw recording) from the FIFO thread.
2. GPU-side vertex fetch: done, on by default (see below).
3. Main thread: ~7% is the job-counter spin (func_0050C818); per-job SPU speed and the
   PM-yield change (idle workers block instead of polling) are the levers.

Status update (later 2026-11-05): with GPU fetch, `SPURS_HOST_SPUS=6` + `SPURS_MAXCONT_MIN=6`,
`SPU_ASYNC_POOL=1` and `PS3_USLEEP_SPIN_MAX=20` (all defaults in main.cpp) the pack race runs
~51-57 fps (p50 ~18-19 ms). FIFO is off the critical path: main never waits on it except a
small RSX-reference wait (func_0072E1E0, usleep(30) on CellGcmControl.ref, 0.15-1.35 ms/frame).
The frame is main's: ~9.7 ms running (including the func_0050C818 job-counter spin), ~5.8 ms in
func_0094CC80 (waiting for a job object's two locks), ~2.4 ms on Havok taskset tasks (cellSync
mutex polls + event_queue_receive). The async backend proxy (`VK_ASYNC_RECORD=1`) gained
nothing at 30 fps and stays off there. Since 2026-11-09, 60 fps mode turns it on: once
the vertex pool moved to host memory, 1440p went from ~48 to 58.0 fps (3 rounds, p50 16.7 ms).
`VK_ASYNC_RECORD=0` turns it off. Timeline tools: `FTRACE=<prefix> work/tools/bench.sh`
(PS3_FTRACE armed by SIGUSR2 at GO+2 s; header base_ns = CLOCK_MONOTONIC) and
`PROF_TRIGGER=<file>` for a preloaded sampler.

### GPU-side vertex fetch (default on; `PS3RECOMP_ENG_GPUFETCH=0` turns it off)

The engine hands the GPU each draw's raw guest bytes instead of decoded vertices
(rsx_draw_engine.c, "GPU-side vertex fetch"; backend hooks fetch_pool / fetch_serial /
draw_fetch). It does not use a fixed-address mirror with per-page uploads. Pages in such a
mirror cannot be rewritten while earlier draws of the same frame still read them: copies
are not allowed inside a render pass, and the game rewrites its dynamic vertex rings within a
frame. Instead:
- Ranges are content-addressed, immutable blocks in a 128 MB pool in host-visible
  memory, so no copy commands are needed. Since 2026-11-09 the pool lives in host memory,
  not the BAR heap. CPU writes into the BAR ran at about 50 MB/s on the RTX 3090 while the
  GPU was busy. Copying about 0.2 MB per frame took 3-7 ms of RSX-thread time at 1440p,
  enough to hold 30 fps mode at about 22 fps. In host memory, 1440p runs at 29.7 fps in
  30 fps mode and about 37 -> 48 fps in 60 fps mode. `PS3RECOMP_GF_VRAM=1` tries the
  BAR first. A block is keyed by the per-frame
  range hash the vertex cache uses, including the SPU io_written generations.
- The pool is a ring. A block is reused only once fetch_serial says every draw that read it
  has completed, and a hot block is copied forward before the head reaches it.
- The vertex shader gets a generated preamble (eng_vs_to_fetch) that does the work the CPU
  used to do:
  - byteswaps and decodes all seven attribute types;
  - applies the base index and the frequency divider;
  - performs the quad/fan/polygon/quad-strip expansions per vertex, exactly as
    rsx_draw_engine_write_topology_indices does.
- The per-draw table (attribute addresses, formats, the viewport epilogue) is 176 bytes of
  VS push constants. Disabled attributes are stride-0 constant blocks.
- Indexed triangle strips (this game cuts them with 0xFFFF restarts) are host strips drawn
  from a byteswapped index block, with primitive restart on.
- Pull draws bind only the transform constants their program reads.
- Everything else takes the CPU path unchanged: inline or immediate vertices, batches that
  are not one contiguous run, and restart values other than all-ones.

Pack racing, 2026-11-05:
- ~100% of draws take the pull path.
- The engine profile's fetch phase drops 5.7-5.9 → 2.0-3.0 ms/frame.
- bench.sh FIFO CPU drops 15.6 → 11.3 ms/frame; fps is unchanged (~41).
- With the FIFO walker's engine-only fast feed (cellGcmSys.c gcm_word_engine_only), the FIFO
  thread sleeps ~40% of the race window. The frame is gated by the main thread's wait in
  func_004B63F0 (sys_timer_usleep), not by FIFO CPU.

The NVIDIA driver's pipeline disk cache stopped keeping entries at its default size, which a
few builds of this port fill. Every run then recompiled each race pipeline on the FIFO thread
(libnvidia-gpucomp 6% of it). main.cpp now sets `__GL_SHADER_DISK_CACHE_SIZE` to 10 GB unless
it is already set.

## VSync experiment (2026-11-10, rolled back)

Tried and taken out again at the player's request: in play the game felt
worse (shaking at least as bad, the FPS counter lower). The code is not in the
tree; these are the findings, for a later attempt.


- **What players saw as shaking at 60 fps** was mostly frame pacing. A
  recording of a 1440p 60 fps race (x11grab, Xwayland window) ran 42-52 fps
  with frames alternating one and two refreshes; with the 60 fps time step
  (port_frame_dt) a two-refresh frame moves everything twice as far, so the
  picture lurched. The game's vblank was also a free 59.94 Hz timer against a
  59.997 Hz display: a repeated frame every ~17 s, and frames finishing near
  the compositor's latch landed on alternate refreshes.
- **Display clock** (libs/video/rsx_vulkan_backend.c, "Display clock"): each
  window present carries a VK_KHR_present_id; a thread waits on it with
  VK_KHR_present_wait and timestamps the moment it reached the screen. Only
  waits that actually blocked count. A small PLL (phase gain 0.15, frequency
  0.02, period clamped to +-3% of the display mode) turns the samples into the
  refresh period and phase; `rsx_vulkan_backend_display_clock` returns them
  once 60 samples agreed and the newest is under 1.5 s old.
- **Vblank on the display grid** (work/port/main.cpp, `vsync_next_tick`): the
  vblank thread ticks on the refresh nearest prev + period, slewing at most
  0.25 ms a tick onto the grid. 120/180/240 Hz tick every n-th refresh; a rate
  that is no multiple of ~60 Hz keeps the 59.94 Hz timer (the game's speed
  is tied to the beat). PS3RECOMP_VSYNC_PHASE_US shifts the beat.
- **Xwayland gives no timing**: on NVIDIA 580 every vkWaitForPresentKHR on an
  Xwayland (SDL x11) window returned at once, "already shown" (1154 of 1154).
  The native Wayland window (SDL_VIDEODRIVER=wayland) blocks until the
  compositor shows the frame, and the clock locks at 59.99-60.00 Hz. main.cpp
  therefore asks SDL for `wayland,x11` when WAYLAND_DISPLAY is set.
- **PS3RECOMP_VSYNC_LOG=1** prints every 10 s how many refreshes each shown
  frame stayed on screen. Windowed 1440p 60 fps race on Wayland, vsync on:
  579-600 of ~600 frames for one refresh in clean stretches.
- **Double present**: frame_clock presented a flip at `fc != last_flip`
  without taking the flip-pending flag, and the next pass's
  take_flip_pending presented the same frame again (vsync off: 68 presents/s
  for 44 game frames). Fixed; FIFO had hidden it by blocking.
- **VSync off** (PS3RECOMP_VSYNC=0, menu): IMMEDIATE (COSMIC offers FIFO,
  IMMEDIATE and FIFO_LATEST_READY, no MAILBOX, as the Apocalypse port noted),
  free 59.94 Hz timer. The menu switch is live: the next present makes the
  swapchain again (after the Apocalypse port's rsx_vulkan_backend_set_vsync).
- **Aspect**: the window present (and FSR's target) fits the frame in the
  window with its shape kept and black bars; a 2560x1440 frame in a maximized
  2560x1305 window had been squashed. PS3RECOMP_STRETCH=1 stretches.
- **HiDPI**: on a 125% COSMIC desktop SDL2's Wayland window counted its size
  in desktop units and the compositor stretched a 2048x1152 surface; the
  window now asks for SDL_WINDOW_ALLOW_HIGHDPI and opens at the frame's
  pixels (2048x1152 units = 2560x1440 px, swapchain 1:1 with the frame).
- **The FPS counter used to read high**: it counts presents, and the double
  present above counted many frames twice (vsync off: 68 presents/s for 44
  game frames; Xwayland's FIFO did not block, so the X11 window had it too).
  The game itself never ran more than one frame per vblank.
- **Kept from the experiment**: the frame keeps its shape in the window
  (vk_fit_rect, PS3RECOMP_STRETCH=1 stretches), the numbered frame sequence
  (PS3RECOMP_VK_SEQ + _TRIGGER) and work/tools/capture_race.sh, and
  PS3RECOMP_DT_LOG=2 (every frame). Removed: the display clock, the vsync
  setting and menu entry, the native Wayland default, the HiDPI flag, the
  present-mode switch and the double-present fix (presents are as before).
- **Shake measurement** (work/tools/capture_race.sh + a phase-correlation
  script): every frame of a race stretch, offscreen, 60 fps with
  PS3RECOMP_DT_MAX=1. Camera jitter after removing the 5-frame trend: 0.24 /
  0.43 px rms (x / y, 720p px), spread over 10-25 Hz, no peak at 30 Hz. The
  game's own 60 fps motion did not show a shake in that stretch.

## Adaptive 60/30 (2026-11-10, rolled back)

Removed after play testing: after a drop to 30 the race ran at double
speed (not investigated; most likely the 1/60 step was doubled twice, once
by the game's own two-vblank handling and once by port_frame_dt). The player prefers a fixed rate, 60 or 30, chosen at
boot with PS3RECOMP_FPS. The findings below still hold.


- **The shaking, measured.** On the player's recording of a 1440p 60 fps
  race (42-52 fps, ~30% of frames on screen for two refreshes), scenery
  motion per frame against the frame's time on screen: a two-refresh frame
  moved 0.69x its share, the one-refresh frame after it 1.36-1.46x. The
  made-up step of port_frame_dt lands a frame after the long one, so below
  60 the picture stalls and jumps several times a second, worst in heavy
  moments (impacts, crashes: when the pad rumbles). Offscreen at a steady
  60 with PS3RECOMP_DT_MAX=1 the game's own motion showed no shake (0.4 px
  rms jitter, no 30 Hz component).
- **Fix** (work/port/port_patches.cpp, fps_adapt): in 60 fps mode, when 3 of
  the last 30 frames missed a vblank, the frame timer's interval
  (timer+0x18, recorded from SetInterval's r3) goes back to 2; the vblank gate
  copies it every frame, so frames are then exactly two vblanks and
  port_frame_dt doubles the 1/60 step: an even 30. Back to 60 after the hold
  time (2 s, doubled up to 32 s by a quick fall back, reset by 10 s at 60)
  once all of the last 60 frames were ready within 0.75 of a vblank.
  "Ready" is the vblank time minus the RSX's wait on the pre-flip semaphore
  (cellGcm_acquire_wait_ns, new in cellGcmSys.c).
- **Measured** (windowed 1440p, race with the crash, x11grab running): at 60,
  1280 of 1294 frames one vblank; at 30, 719 of 724 two vblanks; frame length
  changed 0.7 times a second (the switches) against ~8 before. The HUD's
  target follows (`fps / 30 (adaptive)`). PS3RECOMP_FPS_ADAPT=0 turns it off,
  PS3RECOMP_FPS_ADAPT_LOG=1 logs each frame's vblanks, wait and ready time.
- bench.sh's gdb thread snapshots (GO+12.5 s) stall the game for a moment and
  trip the switch; watch adaptive behaviour with
  `WINDOW=1 SECS=0 DELAY=45 work/tools/capture_race.sh <dir> ...` instead.

## macOS / Metal (2026-11-13)

The port on an Apple Silicon Mac, through the toolkit's Metal backend
(`libs/video/rsx_metal_backend.m`) instead of the Vulkan one. The lift, the
port's hooks and the HLE runtime are the same; `scripts/build.sh` picks the
backend from the host. Brought up on an M1 Max, macOS 27. What it took, in the
order it was found:

- **Build.** `clock_nanosleep` and `__builtin_ia32_pause` do not exist there
  (`include/ps3emu/host_time.h`: `ps3_sleep_until_mono_ns`, `ps3_cpu_relax`).
  Mach-O has no undefined weak references: `spu_fastpaths.c`'s optional
  `..._lifted` symbol needs `-U` at link (`work/port/CMakeLists.txt`). The
  x86 `-march` flags were already conditional; the SPU sources get
  `-ffp-contract=off` on arm64 as well (FMA is always there).
- **First boot** rendered the intro, the menus and a race with no further
  change: the Metal backend already implemented the draw engine's required
  hooks. What it lacked were the optional hooks this port added for Vulkan.
- **Corner snapshots** (`color_snapshot_rect`): without it the race showed the
  right/bottom smear described under *In-race rendering* (the game renders
  into the corner of full-size targets when it lowers its resolution).
- **GPU-side vertex fetch** (`fetch_pool` / `fetch_serial` / `draw_fetch`):
  the pool is a 128 MB shared `MTLBuffer` (unified memory: the CPU writes a
  block, the vertex function reads it, no copy). Pull pipelines have no vertex
  descriptor. The engine's HLSL preamble declares the per-draw table as a
  push-constant block and the pool as (set 1, binding 0); `rsx_shader_msl.cpp`
  gives them `[[buffer(2)]]` and `[[buffer(3)]]` (by decoration the pool would
  land on `buffer(0)`, VPConst's). Indexed strips draw straight from host-order
  indices in the pool; Metal always restarts a strip at the all-ones index.
  Serials are command-buffer serials, published by completion handlers.
  ~100% of race draws take it. 60 fps mode: ~24 -> ~33 fps at that stage.
- **Asynchronous readback** (`readback_async` / `readback_fetch`) for the
  exposure target: the synchronous path committed and waited for the whole
  frame at every present (12-14 ms of a 45 ms frame). Commits no longer wait
  unless asked to (`eng_commit(dst, wait)`); an offscreen present is paced like
  a windowed one (`PS3RECOMP_METAL_HEADLESS_ASYNC=1`, set by the port).
- **Encoder state filtering**: a draw sends only the state that differs from
  the draw before it in the pass (`EngEnc`); a race frame is ~3800 draws.
- **`vs_constants_persist`**, with the constant blocks kept beside the staging
  arena so the first draw after a commit can stage them again; a full record
  stream is committed instead of dropped.
- **Render scale** (`PS3RECOMP_RES_SCALE`), as on Vulkan: targets N times
  their guest size, viewport/scissor/clear rectangles/depth-bias slope scaled
  at the edge, seeds and 2D transfers blown up and readbacks shrunk with a
  region blit (`eng_region_blit`), depth readbacks decimated on the CPU.
- **Present**: the frame keeps its shape in the drawable (`eng_fit_rect`,
  `PS3RECOMP_STRETCH=1` fills), filtered when scaled. The drawable is the
  view's size in pixels (Retina), so a 1280x720-point window shows a
  2560x1440 frame area.
- **Upscaling**: MetalFX's spatial scaler to the size the frame is shown at,
  then the present pass's contrast-adaptive sharpen at the menu's sharpness
  (`PS3RECOMP_FSR=1` / the menu; `rsx_metal_backend_set_upscaler`). It stands
  in for FSR 1, whose two passes are Vulkan compute shaders here. Idle when
  the window is not larger than the frame; needs macOS 13.
- **Menu and HUD**: `libs/video/rsx_ui_metal.mm` implements `rsx_ui.h` with
  Dear ImGui's Metal and macOS backends. AppKit and the ImGui context live on
  the main thread: the present hands its command buffer over with a
  `dispatch_sync` and the UI is built and encoded there, after the frame's
  blit. Keys are read in the backend's event pump (F1, F10, F11 /
  Option+Return, Escape). `PS3RECOMP_UI_SHOT=<file.ppm>` writes the window's
  frame with the UI once (`PS3RECOMP_UI_SHOT_AFTER`, default 120 UI frames).
- **One present per flip** (`work/port/main.cpp`, `present_if_flipped`): the
  frame clock presented on the flip-pending flag and, separately, on the flip
  count, so a flip reached in the drain just before the count check was
  presented twice. In a window that doubled the HUD's frame rate (52 "fps"
  in the 30 fps intro; 30 shown while a race ran slow). The count decides now.
- **Frame dumps**: `PS3RECOMP_METAL_FRAME_DUMP` + `_EVERY`, and
  `PS3RECOMP_METAL_FRAME_SEQ` + `_SEQ_TRIGGER`; `main.cpp` maps the
  `PS3RECOMP_VK_*` names (window, full screen, dump, sequence) onto them, so
  `work/run.sh` and the tools are the same on both systems.
- **Pipeline prewarm**. A pipeline's first use costs a translation, two MSL
  compiles and a pipeline state on the RSX thread (~8 ms warm, far more
  cold), and Metal cannot keep a compiled library on disk. The translated MSL
  is cached (`PS3RECOMP_MSL_CACHE`, in `user/shader_cache`), and the inputs of
  every pipeline made are logged beside it (`pipelines.bin`: each HLSL text
  once, then a small record per pipeline). The next start builds them all on
  a utility-QoS thread while the game boots, and `pipeline_create` finds them
  ready: a second run of the same race took 212 of its 214 pipelines from
  the prewarm, which had made 207 in 0.2 s (Metal's own cache of compiled
  functions makes a repeat build that cheap; the first-ever build is not).
  `PS3RECOMP_METAL_PREWARM=0` turns it off; deleting the file is safe.

### Timers (the largest single finding)

macOS coalesces a plain thread's timers. For a process with no foreground
window, measured on the M1 Max: `nanosleep(50 us)` lasts 79 us, 200 us lasts
300, 1 ms lasts 1.4-1.6 ms and 16.7 ms lasts 22 ms, and
`pthread_cond_timedwait`, `dispatch_semaphore_wait` and `mach_wait_until` are
late by the same shares. The frame here is a chain of short waits (the vblank
beat, JobBatchHandler's 50 us poll, main's 250 us back-offs, 1 ms passes), so
every link ran 30-60% long, and the RSX thread sat idle 40% of a frame that
missed its vblank. A kqueue `EVFILT_TIMER` with `NOTE_CRITICAL` is not
coalesced (50 us -> 60, 1 ms -> 1.04 ms) and needs no real-time class:
`runtime/platform/darwin_precise_sleep.c` keeps one kqueue per thread, arms
the timer a little early and yields the rest. `include/ps3emu/host_time.h`
redirects `nanosleep`/`usleep` to it and is force-included into the runtime
and the port's own sources on Apple. 60 fps mode: ~33 -> ~40 fps (pack,
p50 21.5 ms); 30 fps mode holds its 33.3 ms interval (p90 36 ms).

Also there: `pthread_rwlock` parks in the kernel at the first contention,
where a Windows SRW lock or a futex lock spins. The six SPURS workers spent a
sixth of their time in `_pthread_rwlock_lock_wait` on their instance's lock;
`win32_compat.h`'s SRW locks now try 200 spins first on Apple.

### arm64 code

- `ppu_vmx.h`: NEON forms of vaddfp/vsubfp/vmaddfp/vnmsubfp (the x86 build
  has SSE/FMA ones). Each vmaddfp was four `fmaf` calls out of line, ~5% of
  the race's main thread. Checked bit for bit against the scalar forms over
  160M operations (NaNs, denormals, both NJ settings).
- `spu_helpers.h` had NEON forms of the arithmetic (fa/fm/fma, the integer
  ops) but the estimate and conversion instructions (fi, frest, frsqest,
  cflts, cfltu, csflt, cuflt) were scalar per lane and called out of line:
  `spu_cfltu`, `spu_csflt` and `spu_fi` were ~8% of each job worker, more in
  MultiStream's thread (which runs at ~85% of a core) and Bink's. They now have
  NEON forms by the AVX2 forms' integer rules (csflt/cuflt count leading
  zeros instead of going through a double): `test_spu_float_est.c`, extended
  to run on arm64, 0 mismatches; 1.1-2.6 ns a vector against 2.9-7.1 ns.
- What is left in MultiStream's profile is `spu__fma_fix` (~10%): the exact
  per-lane path a fused multiply-add takes when a lane's host result is not a
  finite single, i.e. an operand is an extended-range word. Its DSP code runs
  whole vectors where some lanes hold such words. Not changed.

### Thread priority and yields (why the game slowed down on a busy Mac)

Two things made the game collapse whenever other processes wanted the CPU
(the intro at 5 fps with twelve busy processes beside it, races swinging
between 14 and 41 fps with the machine's own load):

- **Priority.** A thread made with a bare `pthread_create` runs at the
  default priority, 31, like every other process. The QoS class does not help
  here: for a process that is not the foreground application (started from a
  terminal, or offscreen) a user-interactive thread still shows 31 in
  `ps -M`. An explicit `pthread_setschedparam` is honoured. On Apple the
  runtime's `pthread_create` is redirected (`host_time.h`,
  `darwin_precise_sleep.c`: `ps3_pthread_create`) and every thread starts at
  user-interactive and priority 45 (of the 15..47 a user thread may ask for);
  the prewarm thread lowers itself to 20. `PS3_THREAD_QOS=default` keeps the
  system's choice.
- **Yields.** Darwin's `sched_yield` is `swtch_pri`: it drops the caller to
  the bottom priority until it next runs, so each of the runtime's many short
  yield loops handed a 10 ms time slice to any other process. It is
  redirected to `ps3_sched_yield`: `swtch()`, which only switches to a thread
  of the same or a higher priority, then a few pause instructions.

With both, the intro holds 30 fps beside the same twelve busy processes, and
race rounds repeat within a few fps at a load average of 20.

### The job wait (60 fps mode ~40 -> ~53 fps)

After the above the frame was the main thread's wait for its job batches
(33% of it in `sys_timer_usleep`) while the six SPURS lanes sat parked 64% of
the time: latency, not work. Two changes, both macOS defaults:

- `PS3_USLEEP_CAP` also caps main's own back-off (250 us at lr 0x0094CCA8) at
  60 us (`work/port/main.cpp`). On Linux a shorter poll there measured as a
  loss; with sleeps that end on time it is a gain: ~40 -> ~45 fps.
- `SPURS_PM_SPIN_US=80` (`cellSpurs.c`, `spurs_pm_worker`): a lane that has
  just run looks for its next run for 80 us before it parks on its condition
  variable. ~48 -> ~53 fps (p50 19.7 -> 18.1 ms), same poll settings.

### Measuring on macOS

`work/tools/bench.sh` runs (no per-thread CPU figures: those need `/proc` and
gdb). `/usr/bin/sample <pid> 4 1` is the sampling profiler.
`PS3RECOMP_METAL_STATS=1` prints, every 120 presents, GPU time per frame
(command buffers' `GPUEndTime - GPUStartTime`), command buffers, waited
commits, passes, copies and draws. A race frame is ~5-7 ms of GPU time on the
M1 Max at 720p, in one command buffer with no waits: the GPU is not the limit.

The numbers in this section were taken on a machine that was also running a
virtual machine, a backup and other work (load average 10-40 on 10 cores).
Until the priority and yield fixes below they moved with that load far more
than with any change (14 to 41 fps for one build in 60 fps mode); the later
ones (the job wait) repeat within a few fps.

### Open on macOS

- 60 fps mode does not quite hold 60 on the M1 Max (~53 fps in the pack).
  The RSX thread is now the busiest (two thirds of a frame: per-draw engine
  work and encoding ~3800 draws), then the main thread.
  The Linux-only `PS3_USLEEP_WAKE` / `PS3_USLEEP_PASSWAKE` (futex) variants
  have no macOS form yet (`__ulock_wait` / `os_sync_wait_on_address` would do).
- Timed condition waits (`pthread_cond_timedwait` behind `WaitForSingleObject`
  with a timeout, the SPURS coordinator's 1 ms pass) are still coalesced; only
  sleeps are precise.
- The record stream is encoded on the RSX thread at commit (no equivalent of
  `VK_ASYNC_RECORD` yet).
- Audio through a real device, a controller, saves and the 4K path were not
  exercised beyond starting: the port was driven offscreen with the pad file,
  and in a window for the menu, full screen, 2x scale and upscaler checks.

## Start screen and menus (2026-11-16)

After the RACiT launcher (Ratchet & Clank: A Crack in Time's PC port), the
port opens on a start screen over the disc's PIC1.PNG before the game boots:
Play, Settings, Saves, Game files, Help, Quit.

- **Boot gate.** As in the Apocalypse port: `port_ui_init` before the frame
  clock, `port_ui_backend_ready` on the frame clock once the window is open
  (shows the screen, modal), `port_ui_wait_start` in `main` before the guest
  runs. Offscreen runs, `--play`, `PS3_SKIP_START=1` (every `INST` run) and
  `[launcher] skip_start` boot at once. Under the start screen the frame clock
  presents ~60 times a second instead of once per 1 ms poll.
- **Settings read at start** (scale, fps, stretch, camera shake, catch-up,
  folders): Play on the start screen restarts the process with them
  (`execve`, `PS3_SKIP_START=1`), which costs only the start-up since nothing
  has booted. `port_settings_restart_env` drops the variables this run
  exported from the file, so the new process reads the file again rather than
  seeing them as set by the user (which would pin them).
- **Pinned rows.** `port_settings_note_env` records which variables the user
  set before export; those rows are greyed out with the variable on hover. The
  folder lookups (`port_paths_*`) read that snapshot, not the live
  environment, or a change on the Game files page would hide behind the value
  this run exported.
- **No game.** If EBOOT.elf does not load, a windowed run still opens on the
  Game files page with Play off (`main` waits on the start screen, then exits);
  choosing the folder and pressing Play restarts into it.
- **Pads on the start screen.** Before the boot nothing has started SDL's
  controller support. `port_ui_backend_ready` starts it on the frame-clock
  thread (the one pumping the window's events) while the game is not yet
  running, so the cellPadInit race the macOS work found
  (`g_pad_sdl_ready`) cannot happen; the Controller page reads pads on the
  start screen on that basis. Not on macOS (AppKit/GameController there).
- **Fonts.** The toolkit fell back to ImGui's 13 px bitmap font when Inter or
  Noto Sans *Medium* was missing (Debian/Ubuntu have Noto Sans Regular only),
  and drew titles by scaling that bitmap font 3x: pixelated. rsx_ui now also
  looks for Noto Sans Regular, Ubuntu, DejaVu and Liberation, takes
  `PS3RECOMP_UI_TITLE_FONT`, and falls back to the body font's file at 3x for
  titles. The port passes the game's own menu font (`framdcn.ttf`, which the
  game unpacks beside the disc folder on its first run) as the title font.
- **PIC1.PNG** has a blank white box where the PS3 laid the icon; it sits
  behind the menu, so the main page's panel is near-opaque (0.90).
- Pages: `ui.cpp` (start screen, Display/Gameplay/Controller/Keys, HUD),
  `ui_game.cpp` (folder checks incl. the EBOOT.elf SHA-256 in a background
  thread, PARAM.SFO title id, `ms2.psarc` magic; a pad-friendly folder
  picker), `ui_saves.cpp` (backups in `user/backups/<time>-<why>`, pruning,
  restore via a staging folder, start screen only).

### The in-game menu after the PS3 home menu (2026-11-16)

The first in-game menu was the start screen's six tabs in a window; quitting
took PS, R1 three times and more. It is now a home-menu panel after RPCS3's
overlay (themed as the Gran Turismo 6 PC launcher does): Resume, Settings,
Quit game, with the settings as Left/Right rows. Folders, saves and the
controller test stay on the start screen.

- **Select+Start** opens and closes it at once, like Home (it took a half
  second hold). Closing with a button still down (Cross on Resume, the chord)
  keeps the game's neutral pad until every button is up: Start would pause
  the game, Cross accelerate (`rsx_ui_frame`, `g_pad_ui_capture`).
- **Own cursor, not ImGui nav.** ImGui's nav lost its place when full screen
  changed the window's size, and Triangle is its gamepad "input" key, which
  activates the item under the cursor: Triangle pressed Resume while it
  opened the quit dialog. The menu's lists keep their own row index; the menu
  also owns Triangle (`SetKeyOwner`), which keeps nav from using it on the
  start screen. A focus asked for from inside a list (choosing a page) now
  takes effect on the next frame: the rows after it in the same frame took
  it and vanished.
- **Pads under `--play`.** ImGui lists pads again only on a "controller added"
  event, and cellPad drained every joystick/controller event from SDL's queue
  on the game's thread, so with no start screen the menu saw no pad at all.
  rsx_ui now lists pads again once SDL's controller support is up, and
  cellPad leaves controller button events in the queue for the window, which
  hands them to ImGui as they happen (a tap shorter than a loading hitch is
  not lost to ImGui's once-a-frame poll). With no window reading them, cellPad
  drops them once more than 64 are queued.
- `rsx_ui_menu_opens()` counts openings, so each opening starts on Resume.
