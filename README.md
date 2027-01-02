# goose-pipewire

A PipeWire client for Goose programs, written in Goose. It captures screens,
windows and cameras as pixels, and microphones or whatever a speaker plays as
samples. It talks to the PipeWire server directly and does not use libpipewire.

| Import | Provides |
|---|---|
| `pipewire.connection` | `connect`, `close` and the wire protocol |
| `pipewire.registry` | `list_nodes`: what can be captured |
| `pipewire.stream` | `capture_video`, `capture_audio`, `next_frame`, `copy_frame`, `next_audio`, `stop` |
| `pipewire.portal` | `share_screen`: the desktop's own dialog for picking a screen, which GNOME, KDE and sandboxes insist on |

## Use

Place [src/pipewire](src/pipewire) next to your program's main file. Compile
with `goosew`, and link with `wtime-aot` and the
[Linux host](https://github.com/mewhhaha/goose-to-wasm/tree/main/host/linux) of
goose-to-wasm, which makes the system calls. [build.sh](build.sh) has the exact
commands. No C compiler is needed.

Keep `--wasm-max-pages 65535` when you capture large screens: with the default,
an array cannot hold a 4K frame and the program ends.

```goose
import std;
import pipewire.connection;
import pipewire.stream;

fn main() {
    var c = pipewire::Connection {};
    var s = pipewire::Stream {};
    if !pipewire::connect(c, "", "my-program") || !pipewire::capture_video(c, s, pipewire::VideoRequest {}) {
        print(c.error[..]);
        return;
    }
    var frame = pipewire::Frame {};
    var pixels: u8[>..] = [];
    while pipewire::next_frame(c, s, frame, 5000) == pipewire::Wait.Ready {
        if pipewire::copy_frame(s, frame, frame.crop, pixels) {
            print(frame.crop.width, "x", frame.crop.height, ", ", pixels.len, " bytes");
        }
    }
    print(c.error[..]);
    pipewire::stop(c, s);
    pipewire::close(c);
}
```

[src/capture.goose](src/capture.goose) is a complete example with sound and
the screen dialog. Try it with `./build.sh` and then:

```sh
./build/capture list                    # what there is to capture
./build/capture share 10 > screen.raw   # ask the user, then take 10 frames
./build/capture playback "" 480000 > sound.raw   # ten seconds of the default speaker
```

### Video

- A frame is 4 bytes a pixel. `frame.format` tells the order: `BGRX`, `BGRA`,
  `RGBX` or `RGBA`.
- `next_frame` gives the newest frame and skips older ones. `s.dropped` counts
  those.
- The pixels are in memory shared with the source. Copy them out before the
  next call, and look at the result of `copy_frame`: it is false when the
  source took the memory back in the meantime.
- `frame.crop` is the part with the picture, and can change with any frame.
  `frame.damage` lists what changed since the previous frame of the source,
  or is empty if the source does not say. After `s.dropped` went up, it does
  not cover the frames that were skipped.
- A still screen sends no frames, so `Wait.Timeout` is not a failure.

### Sound

- Samples are 32-bit floats, one for each channel in turn, at `s.rate`.
- Call `next_audio` at least every 20 ms or so. The server does not wait, and
  what nobody takes is lost.

### Several captures

A connection holds one stream at a time. To capture a screen and sound in the
same program, open two connections and wait for `c.fd` and `s.wake_fd` of both,
then call `next_frame` and `next_audio` with a timeout of 0.

## Limits

- Linux on x86-64 only so far. The code does not depend on the processor, but
  nobody has tested it on arm64.
- No DMA-BUF. Frames that exist only on the graphics card are not offered to
  us, so the desktop copies them into ordinary memory first.
- No playback, no virtual cameras or microphones, no volume control.
- The mouse pointer is part of the picture or left out. Its position is not
  available separately.

## Tests

[tests/test.py](tests/test.py) starts a private PipeWire server with
WirePlumber, and compares what is captured with what an independent C program
sends, byte by byte. It also covers slow readers, resized windows, sources and
servers that go away, and broken messages. These server versions have passed:

| PipeWire | WirePlumber | System |
|---|---|---|
| 1.0.5 | 0.4.17 | Ubuntu 24.04 |
| 1.4.2 | 0.5.8 | Debian 13 |
| 1.6.12 | 0.5.21 | Debian unstable |

The portal is tested against [a stand-in](tests/portal.py), not yet against a
real GNOME or KDE desktop.
