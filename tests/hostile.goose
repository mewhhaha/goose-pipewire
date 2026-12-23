// Feeds broken messages to every handler, with standard input as the shared
// memory they point into. Any access out of bounds ends the program.
import std;
import os;
import pipewire.sys;
import pipewire.pod;
import pipewire.connection;
import pipewire.registry;
import pipewire.stream;
import pipewire.dbus;
import pipewire.portal;

var seed: u64 = 88172645463325252;
fn random(n: i64) -> i64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return ((seed >> 1) as! i64) % n;
}
fn number() -> i64 {
    let pick = random(8);
    if pick < 5 { return random(4); }
    if pick == 5 { return random(5000) * 8; }
    if pick == 6 { return -1 - random(3); }
    return random(1 << 31);
}

// A message that starts out plausible for the operation.
fn compose(b: u8[>..]&, op: i64) {
    b.clear();
    let outer = pipewire::begin_struct(b);
    if op == 7 {
        for n in [0, 0, 4, 0] { if n == 4 { pipewire::write_id(b, 4); } else { pipewire::write_int(b, n); } }
        let o = pipewire::begin_object(b, 0x40003, 4);
        pipewire::write_key(b, 0x20001);
        pipewire::write_id(b, 8);
        pipewire::write_key(b, 0x20003);
        pipewire::write_pair(b, 10, (1 + random(40)) as! u32, (1 + random(40)) as! u32);
        pipewire::write_key(b, 0x10001);
        pipewire::write_id(b, 518);
        pipewire::end(b, o);
    } else if op == 8 {
        pipewire::write_int(b, 0);
        for i in 3 { pipewire::write_int(b, 0); }
        let count = random(4);
        pipewire::write_int(b, count);
        for i in count {
            for n in [0, random(8) * 512, 512 + random(8) * 512, 4] { pipewire::write_int(b, n); }
            for kind in [1, 2, 3, 7] { pipewire::write_id(b, kind as! u32); pipewire::write_int(b, 8 << random(6)); }
            pipewire::write_int(b, 1);
            pipewire::write_id(b, if random(2) == 0 { 1 } else { 4 });
            for n in [0, 0, random(8) * 8, random(8192)] { pipewire::write_int(b, n); }
        }
    } else if op == 9 {
        for n in [0, 0, 0] { pipewire::write_int(b, n); }
        pipewire::write_id(b, if random(2) == 0 { 1 } else { 10 });
        for n in [0, random(100) * 8, 16] { pipewire::write_int(b, n); }
    } else if op == 2 {
        pipewire::write_id(b, 7);
        for n in [0, random(64) * 8, 200] { pipewire::write_int(b, n); }
    } else {
        for i in random(9) { if random(3) == 0 { pipewire::write_id(b, random(12) as! u32); } else { pipewire::write_int(b, number()); } }
    }
    pipewire::end(b, outer);
}

fn damage(b: u8[>..]&) {
    for i in random(4) {
        if b.len == 0 { return; }
        let at = random(b.len);
        if random(6) == 0 { b.resize(at, 0); }
        else if random(2) == 0 { b[at] = random(256) as! u8; }
        else { b[at & ~3] = random(12) as! u8; }
    }
}

fn streams(rounds: i64) -> i64 {
    var shown: i64 = 0;
    for audio in [false, true] {
        var c = pipewire::Connection {};
        var s = pipewire::Stream {};
        s.id = 2;
        s.audio = audio;
        s.channels = if audio { 2 } else { 1 };
        s.running = true;
        c.memory.push(pipewire::Memory { id: 0, fd: 0 });
        var frame = pipewire::Frame {};
        var pixels: u8[>..] = [];
        // Broken timing makes cycles of sound long, and so slow to go through.
        for i in if audio { rounds / 50 } else { rounds } {
            var m = pipewire::Message {};
            m.id = if random(12) == 0 { 0 } else { 2 };
            m.op = random(12);
            // Losing the shared memory would end the useful part early.
            if m.id == 0 && m.op == 7 { continue; }
            compose(m.body, m.op);
            if random(2) == 0 { damage(m.body); }
            let _ = pipewire::handle_stream(c, s, m);
            c.outgoing.clear();
            c.error.clear();
            if audio { pipewire::take_audio(s); shown += s.samples.len; s.samples.clear(); }
            else {
                pipewire::take_video(s);
                if s.fresh.active {
                    s.lent = s.fresh;
                    s.fresh.active = false;
                    frame = s.frame;
                    if pipewire::copy_frame(s, frame, frame.crop, pixels) { shown += 1; }
                }
            }
            // As a source would leave it.
            for &x in s.mixes {
                if x.io.at != 0 && s.buffers.len > 0 {
                    pipewire::store32(x.io.at, 2);
                    pipewire::store32(x.io.at + 4, random(4) as! u32);
                    let b = s.buffers[random(s.buffers.len)];
                    pipewire::store32(b.chunk, random(64) as! u32);
                    pipewire::store32(b.chunk + 4, random(9000) as! u32);
                    pipewire::store32(b.chunk + 8, random(200) as! u32);
                    pipewire::store32(b.chunk + 12, random(2) as! u32);
                    if b.header != 0 { pipewire::store32(b.header, random(3) as! u32); }
                }
            }
        }
    }
    return shown;
}

fn others(rounds: i64) {
    let samples: const u8[:][3] = ["ua{sv}", "a(ua{sv})", "(iiv)a()ayd"];
    for i in rounds {
        var body: u8[>..] = [];
        var nodes: pipewire::Node[>..] = [];
        compose(body, 0);
        damage(body);
        pipewire::add_node(body, nodes);

        body.clear();
        pipewire::bus_u32(body, 0);
        let mark = pipewire::bus_begin_dictionary(body);
        pipewire::text_option(body, "session_handle", "/a/b");
        pipewire::number_option(body, "x", random(100));
        pipewire::bus_entry(body, "streams", "a(ua{sv})");
        pipewire::bus_u32(body, (8 + random(8)) as! u32);
        pipewire::pad_to(body, 8);
        for n in 4 { pipewire::bus_u32(body, random(12) as! u32); }
        pipewire::bus_end_dictionary(body, mark);
        damage(body);
        var p = pipewire::Portal {};
        pipewire::read_results(p, body);
        var r = pipewire::BusReader { data: body };
        let signature = samples[random(3)];
        var at: i64 = 0;
        while r.ok && at < signature.len { at = pipewire::skip_value(r, signature, at, 0); }

        var b = pipewire::Bus {};
        var m = pipewire::BusMessage {};
        for n in 16 + random(80) { b.incoming.push(random(12) as! u8); }
        let _ = pipewire::open_bus_message(b, m, b.incoming.len - 16, b.incoming.len, 0);
    }
}

fn main() {
    let shown = streams(150000);
    others(100000);
    print("ok: ", shown > 1000);
}
