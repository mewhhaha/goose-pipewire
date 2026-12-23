// Captures as slowly as a busy encoder would, to check two promises: a frame
// stays unchanged while the caller holds it, and the next one is a new one.
// Then it captures again on the same connection, and times out on request.
import std;
import os;
import pipewire.connection;
import pipewire.stream;

fn check(ok: bool, what: const u8[:], c: pipewire::Connection&) {
    if ok { return; }
    print("failed: ", what, " (", c.error[..], ")");
    exit(1);
}

fn main() {
    let argv = args();
    var c = pipewire::Connection {};
    check(pipewire::connect(c, "", "goose-hold"), "connect", c);
    for round in 2 {
        var s = pipewire::Stream {};
        check(pipewire::capture_video(c, s, pipewire::VideoRequest { target: argv[1] }), "capture", c);
        var frame = pipewire::Frame {};
        var last: i64 = -1;
        var before: u8[>..] = [];
        var after: u8[>..] = [];
        for i in 5 {
            check(pipewire::next_frame(c, s, frame, 5000) == pipewire::Wait.Ready, "next_frame", c);
            check(frame.sequence > last, "a new frame", c);
            last = frame.sequence;
            check(pipewire::copy_frame(s, frame, frame.crop, before), "copy", c);
            // The graph goes on in the meantime.
            let until = clock_ns() + 150000000;
            while clock_ns() < until { check(pipewire::pump(c, s, 10), "pump", c); }
            check(pipewire::copy_frame(s, frame, frame.crop, after), "copy again", c);
            check(before.len > 0 && before[..] == after[..], "unchanged while held", c);
        }
        check(s.dropped > 5, "skipped frames are counted", c);
        let old = frame;
        check(pipewire::next_frame(c, s, frame, 5000) == pipewire::Wait.Ready, "next_frame", c);
        check(!pipewire::copy_frame(s, old, old.crop, after), "an old frame is refused", c);
        pipewire::stop(c, s);
    }
    // The previous target ends up missing, and nothing else may take its place.
    var s = pipewire::Stream {};
    check(pipewire::capture_video(c, s, pipewire::VideoRequest { target: "no-such-node" }), "capture", c);
    var frame = pipewire::Frame {};
    let start = clock_ns();
    check(pipewire::next_frame(c, s, frame, 3000) == pipewire::Wait.Failed, "a missing target fails", c);
    check(clock_ns() - start < 2500000000, "a missing target fails early", c);
    print("ok: ", c.error[..]);
}
