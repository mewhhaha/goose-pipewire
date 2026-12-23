// Lists what can be captured, or writes captured video or audio to stdout.
import std;
import os;
import binary;
import pipewire.connection;
import pipewire.registry;
import pipewire.stream;
import pipewire.dbus;
import pipewire.portal;

fn fail(c: pipewire::Connection&, what: const u8[:]) {
    var text: u8[>..] = [];
    format(text, "capture: ", if c.error.len > 0 { c.error[..] } else { what }, "\n");
    write_stderr(text);
    exit(1);
}

fn list(c: pipewire::Connection&) {
    var nodes: pipewire::Node[>..] = [];
    if !pipewire::list_nodes(c, nodes, 2000) { fail(c, "cannot list nodes"); }
    for &n in nodes { print(n.serial, "\t", n.class, "\t", n.name, "\t", n.description); }
}

// Raw pixels, 4 bytes each, one frame after the other.
fn video(c: pipewire::Connection&, target: const u8[:], count: i64) {
    var s = pipewire::Stream {};
    if !pipewire::capture_video(c, s, pipewire::VideoRequest { target: target }) { fail(c, "cannot capture"); }
    var frame = pipewire::Frame {};
    var pixels: u8[>..] = [];
    for i in count {
        let got = pipewire::next_frame(c, s, frame, 5000);
        if got != pipewire::Wait.Ready { fail(c, "no frame arrived within 5 seconds"); }
        if !pipewire::copy_frame(s, frame, frame.crop, pixels) { fail(c, "the frame is gone"); }
        var line: u8[>..] = [];
        format(line, "frame ", frame.sequence, " ", frame.crop.width, "x", frame.crop.height, " format ", frame.format, "\n");
        write_stderr(line);
        write_stdout(pixels);
    }
    pipewire::stop(c, s);
}

// Lets the user pick a screen in the desktop's own dialog.
fn share(count: i64) {
    var bus = pipewire::Bus {};
    var p = pipewire::Portal {};
    var c = pipewire::Connection {};
    let answer = pipewire::share_screen(bus, p, pipewire::ShareRequest {}, 60000);
    if answer == pipewire::Answer.Declined { fail(c, "the user declined"); }
    if answer != pipewire::Answer.Shared { fail(c, bus.error); }
    if !pipewire::share_connect(bus, p, c, "goose-capture") { fail(c, "cannot connect"); }
    var target: u8[>..] = [];
    format(target, p.shared[0].serial);
    video(c, target, count);
    pipewire::close(c);
    pipewire::share_end(bus, p);
}

// 32-bit little-endian floats, the channels in turn.
fn audio(c: pipewire::Connection&, target: const u8[:], count: i64, kind: const u8[:]) {
    var s = pipewire::Stream {};
    let request = pipewire::AudioRequest {
        target: target,
        channels: if kind == "mono" { 1 } else { 2 },
        playback: kind == "playback",
    };
    if !pipewire::capture_audio(c, s, request) { fail(c, "cannot capture"); }
    var sound: f32[>..] = [];
    while sound.len < count * s.channels {
        let got = pipewire::next_audio(c, s, sound, 5000);
        if got != pipewire::Wait.Ready { fail(c, "no sound arrived within 5 seconds"); }
    }
    var bytes: u8[>..] = [];
    for v in sound[..count * s.channels] {
        let bits = binary::bits_of_f32(v);
        for i in 4 { bytes.push((bits >> (8 * i)) as! u8); }
    }
    write_stdout(bytes);
    var line: u8[>..] = [];
    format(line, "rate ", s.rate, " channels ", s.channels, "\n");
    write_stderr(line);
    pipewire::stop(c, s);
}

fn main() {
    let argv = args();
    var count: i64 = 0;
    if argv.len == 4 { let n, ok = parse_int(argv[3]); if ok { count = n; } }
    let known = argv.len == 4 && count > 0
        && (argv[1] == "video" || argv[1] == "audio" || argv[1] == "mono" || argv[1] == "playback");
    if argv.len == 3 && argv[1] == "share" {
        let n, ok = parse_int(argv[2]);
        if ok && n > 0 { share(n); return; }
    }
    if !known && !(argv.len == 2 && argv[1] == "list") {
        write_stderr("usage: capture list | share FRAMES | video TARGET FRAMES | audio TARGET SAMPLES | mono TARGET SAMPLES | playback TARGET SAMPLES\nAn empty TARGET means the default.\n");
        exit(2);
    }
    var c = pipewire::Connection {};
    if !pipewire::connect(c, "", "goose-capture") { fail(c, "cannot connect"); }
    if argv[1] == "list" { list(c); }
    else if argv[1] == "video" { video(c, argv[2], count); }
    else { audio(c, argv[2], count, argv[1]); }
    pipewire::close(c);
}
