# i-raw: raw image input

this module uses either the rawspeed library (c++) or the rawler library
(rust) to decode raw photographs. optionally it can try libraw (c++) first, and
only use rawler for the files libraw can't read.

select one in `bin/config.mk`:

* `VKDT_USE_RAWINPUT=1` rawspeed
* `VKDT_USE_RAWINPUT=2` rawler (default)
* `VKDT_USE_RAWINPUT=3` libraw, then rawler

use libraw if you have nikon high efficiency raw files (he/he*). it comes with
different white levels for some cameras, so images may turn out slightly
brighter or darker than with rawler. run `vkdt -d perf` to see which library
loaded an image.

note that nikon he/he* is based on ticoraw/jpeg xs, which may be covered by
patents. the licence of libraw does not include these, so check before you
distribute binaries built with this option.

## parameters

* `filename` the input file name
* `noise a` the gaussian part of the gaussian/poissonian noise model
* `noise b` the poissonian parameter of the same
* `startid` the first image in a timelapse series

if both noise parameters are set to `0.0`, `vkdt` will load the noise profiles
from `data/nprof/*`. see [noise profiling](../../../../doc/howto/noise-profiling/readme.md)
for how to create a profile.

## timelapses

this module supports loading sequences of raw files. the raw files
need to be same orientation, same resolution, same camera, and
currently it's best to have same iso value too. all metadata will be
read once for the first image in the sequence and used for all the
other images too.

to use this feature, set `filename` to something like `IMG_%04d.CR2`
and `startid` to 944 if your first image is called `IMG_0944.CR2`. you
can then use the animation feature of `vkdt` to play back the
sequence. in the `.cfg`, be sure to set `frames:10` if you have ten
subsequently numbered raw files, and set `fps:1` for one frame per
second. if you set `fps` to something faster than your ssd/gpu can
deliver, you will experience frame drops.

you may want to checkout the keyframes feature to gradually modify
exposure for instance (see `examples/keyframes.cfg`, or the `ctrl-k`
hotkey to create keyframes from the gui when hovering over controls.

## for developers: updating

to update to upstream rawler, delete the `Cargo.lock` file in the `rawloader-c` subdirectory.
the `Cargo.toml` file points to the main git branch already and will update during the next
build (regular top level `make`).

nixos requires an updated hash in `flake.nix` too.

to update libraw, change `LIBRAW_COMMIT` in `flat.mk`. this uses a snapshot from
the master branch because the decoder for nikon he/he* is not in a release yet.
