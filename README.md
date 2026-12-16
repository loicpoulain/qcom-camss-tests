# qcom-camss-tests

Qualcomm CAMSS test suite, to run manually or from LAVA.

```
lib/                         shared helpers, CAMSS pipeline discovery
tools/camss-capture.sh       capture engine (media-ctl setup, capture, checks)
configs/sensors/             optional per-sensor settings (test pattern, digests)
configs/pipelines/           explicit pipeline examples for camss-capture
tests/<name>/<name>.sh       test script
tests/<name>/<name>.yaml     LAVA test definition
```

Each test writes to `output/<test>/` (or `-o DIR`): `result.txt` with all
results, `logs/<case>.log`, and `<case>/` for artifacts (frames, images).
Results are also reported to LAVA when `lava-test-case` is available. See
`-h` of each script for options.

## v4l2-compliance

Runs v4l2-compliance on each media and V4L2 node. Requires `v4l-utils`.

```sh
./tests/v4l2-compliance/v4l2-compliance.sh -d qcom-camss
```

## camss-simple-capture

Captures from each sensor or TPG through the default path (first route, one
mode), with the real sensor image.

```sh
./tests/camss-simple-capture/camss-simple-capture.sh
```

## camss-pipeline

Captures from each sensor or TPG in its modes and through every route
(csiphy, csid, vfe rdi/pix) discovered from the media graph, with no board
configuration. With a test pattern in `configs/sensors/<driver>.conf`,
frames are checked against reference digests. A sample image of each
capture is saved as PPM/PGM.

```sh
./tests/camss-pipeline/camss-pipeline.sh -l     # list pipelines
./tests/camss-pipeline/camss-pipeline.sh        # -a for all routes x modes
```

## camss-tpg

Tests the CAMSS hardware test pattern generators (`msm_tpgN`), skipped on
platforms without: every pattern, format, a set of sizes and every route.
Payload patterns are checked byte exact (0x55/0xAA, user payload), and the
frames must be identical on every route and TPG, and differ per pattern.

```sh
./tests/camss-tpg/camss-tpg.sh -l     # list pipelines
./tests/camss-tpg/camss-tpg.sh
```

## ope-m2m

Functional tests of the Offline Processing Engine (OPE), run with the
[camss-isp-m2m](https://github.com/loicpoulain/camss-isp-m2m) tool. A
statically linked aarch64 build is provided in `bin/aarch64/`, see
`bin/README.md`.
Test cases are grouped: simple (sizes, stripe counts, input and output
formats), formats (every input/output format pair), scaling, crop,
compose, colorbar (checks the colours of a generated colour bar image,
including at the 0 and 255 limits),
params (ISP parameters, gamma) and pipeline (depth, frame rate), plus an
optional stress run.

A case passes when all frames are processed, no OPE error or kernel warning
is logged, and the processing time per frame is plausible for the hardware.
The throughput of each case is reported as a measurement.

```sh
./tests/ope-m2m/ope-m2m.sh
./tests/ope-m2m/ope-m2m.sh -g scaling,crop
./tests/ope-m2m/ope-m2m.sh -g all -T 60
./tests/ope-m2m/ope-m2m.sh -b ~/camss-isp-m2m   # another build of the tool
```

Logs are written to `output/logs/<case>.log`. The colour bar cases also keep
their generated input and last output frame in `output/<case>/` (`input.bin`,
`frame.bin`), with viewable `input.pgm` and `frame.ppm` (`frame.pgm` for
GREY) unless `-i false` is given.

## camss-reload

Repeatedly unbinds/binds the CAMSS devices (sysfs) and unloads/reloads the
module, and checks that the media topology comes back unchanged with no
kernel warnings. With `-c true`, runs camss-simple-capture after each
reload. Skipped if CAMSS nodes are in use, unless `-f true` (kills the
users). Requires root.

```sh
./tests/camss-reload/camss-reload.sh -i 20
```
