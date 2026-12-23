// Uses one Connection and one Stream again and again: after an error, and
// for sound after sound. The second capture must not begin with the first's.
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
    var s = pipewire::Stream {};
    check(!pipewire::connect(c, "nothing-here", "goose-reuse"), "connecting to nothing", c);
    for round in 3 {
        check(pipewire::connect(c, "", "goose-reuse"), "connect again", c);
        check(c.error.len == 0, "no old error", c);
        for part in 2 {
            check(pipewire::capture_audio(c, s, pipewire::AudioRequest { target: argv[1] }), "capture", c);
            check(s.samples.len == 0, "no old sound", c);
            var sound: f32[>..] = [];
            while sound.len < 9600 {
                check(pipewire::next_audio(c, s, sound, 5000) == pipewire::Wait.Ready, "next_audio", c);
            }
            // Leave some behind, as a program that stops in the middle does.
            while s.samples.len == 0 { check(pipewire::pump(c, s, 1000), "pump", c); }
            pipewire::stop(c, s);
        }
        pipewire::close(c);
    }
    // Two links feed one stream here, and only one of them goes away.
    s.fresh = pipewire::Holding { active: true, port: 0, mix: 1, index: 0 };
    s.lent = pipewire::Holding { active: true, port: 0, mix: 2, index: 0 };
    pipewire::clear_buffers(s, 0, 1);
    check(!s.fresh.active && s.lent.active, "the other link keeps its frame", c);
    print("ok");
}
