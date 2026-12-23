# Contributing to goose-pipewire

The library is Goose alone, built with `goosew` and `wtime-aot`. C and Python
may only appear in tests.

## Rules for the code

- Only `src/pipewire/sys.goose` may call the operating system. Its `linux_`
  functions come from `host/linux` in goose-to-wasm, which `build.sh` pins. A
  new call has to be added there first.
- Abort on mistakes in the caller's code. Report anything that the server, a
  source, the portal or the user can cause.
- A source writes to the memory we read. Read each number from it once, and
  check it before use.
- `take_video` and `take_audio` run inside a cycle of the graph. They must
  never wait.
- The activation record in `stream.goose` is not a stable interface of
  PipeWire. Compare its offsets with the source of each new release.

## Before a change lands

Install the packages that [test.yml](.github/workflows/test.yml) lists, then
run this at both `GOOSE_OPT=-O0` and `-O2`:

```sh
./build.sh src/capture.goose tests/hold.goose tests/both.goose tests/reuse.goose tests/hostile.goose
./tests/build_source.sh
/usr/bin/python3 tests/test.py
```

A change to negotiation or to the cycle also needs a run against newer
servers, for which a Debian root with `mmdebstrap` and `chroot` is enough.
Servers since 1.2 schedule streams differently from 1.0.
