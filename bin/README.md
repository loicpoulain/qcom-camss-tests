# Prebuilt tools

Statically linked binaries used by the tests, so that they run on any image
of the matching architecture without installing dependencies. Binaries are
stored under `bin/<arch>/`, `<arch>` being the output of `uname -m`.

## camss-isp-m2m

Used by `tests/ope-m2m`.

- Source: https://github.com/loicpoulain/camss-isp-m2m
- Revision: 4dd30d8
- Built without GStreamer support (the `-g` option is not available).

Rebuild, natively on an aarch64 host or with a cross file:

```sh
meson setup build-static -Dstatic=true -Dbuildtype=release
ninja -C build-static
strip -o bin/aarch64/camss-isp-m2m build-static/camss-isp-m2m
```

Update the revision above when replacing the binary.
