// Capturing: a node of our own in the server's graph, whose input ports the
// session manager links to a screen, camera, microphone or speaker monitor.
//
// The server hands over shared memory for everything that happens while
// capturing. In each cycle it writes to an eventfd, we take the filled
// buffer out of the io area, put an empty one in, and signal the nodes that
// wait for us. The connection's socket is only for setting things up.
namespace pipewire;

import std;
import os;
import pipewire.sys;
import pipewire.pod;
import pipewire.connection;
import pipewire.registry;

// Video formats: 4 bytes a pixel, named in memory order.
const RGBX: u32 = 7;
const BGRX: u32 = 8;
const RGBA: u32 = 11;
const BGRA: u32 = 12;

const MAX_CHANNELS: i64 = 8;

struct Rect { x: i64 = 0, y: i64 = 0, width: i64 = 0, height: i64 = 0 }

// One video frame. Its pixels stay in shared memory until the next call to
// `next_frame`, so copy what you need with `copy_frame`.
struct Frame {
    format: u32 = 0,
    width: i64 = 0,
    height: i64 = 0,
    crop: Rect = Rect {},          // the part that holds the picture
    damage: Rect[..16] = [],       // what changed, or empty if unknown
    pts: i64 = -1,                 // nanoseconds, -1 if the source gives none
    sequence: i64 = 0,
    number: i64 = 0,
    at: u64 = 0,
    stride: i64 = 0,
}

enum Wait { Ready, Timeout, Failed }

// Where to capture from: a node's name or serial, or empty for the default.
struct VideoRequest {
    target: const u8[:] = "",
    name: const u8[:] = "goose-video",
    max_rate: i64 = 0,             // frames a second, 0 for no limit
}
struct AudioRequest {
    target: const u8[:] = "",
    name: const u8[:] = "goose-audio",
    channels: i64 = 2,             // 1 for mono, 2 for stereo
    playback: bool = false,        // record what a speaker plays, not a microphone
}

struct Target { node: i64, fd: i32, map: Map }
// Where a link hands over buffers. An asynchronous link has two io areas, and
// the parity of the cycle tells which one to read.
struct Mix { port: i64, id: i64, io: Map = Map {}, double: bool = false, empty: u32[..64] = [] }
struct Buffer {
    port: i64,
    mix: i64,
    index: u32,
    info: Map,
    header: u64 = 0,
    crop: u64 = 0,
    busy: u64 = 0,
    damage: u64 = 0,
    damage_count: i64 = 0,
    chunk: u64 = 0,
    data: Map = Map {},
    data_at: u64 = 0,
    size: i64 = 0,
}
struct Holding { active: bool = false, port: i64 = 0, mix: i64 = 0, index: u32 = 0, number: i64 = 0 }

root struct Stream {
    id: i64 = -1,
    node: i64 = -1,                // our node's id in the graph
    audio: bool = false,
    channels: i64 = 0,
    max_rate: i64 = 0,
    rate: i64 = 0,                 // samples a second, known once audio flows
    format: u32 = 0,               // video format, 0 until agreed
    width: i64 = 0,
    height: i64 = 0,
    port_updates: i64 = 0,
    running: bool = false,
    wake_fd: i32 = -1,
    done_fd: i32 = -1,
    activation: Map = Map {},
    position: Map = Map {},
    targets: Target[>..<] = [],
    mixes: Mix[>..<] = [],
    buffers: Buffer[>..<] = [],
    frame: Frame = Frame {},
    fresh: Holding = Holding {},   // the newest frame, not handed out yet
    lent: Holding = Holding {},    // the frame that the caller is using
    frames: i64 = 0,
    dropped: i64 = 0,              // frames replaced before anyone took them
    samples: f32[>..<] = [],       // interleaved
    channel: f32[>..<] = [],
    addend: f32[>..<] = [],
}

// ---- Setting up ----

const NODE_UPDATE: i64 = 2;
const PORT_UPDATE: i64 = 3;
const SET_ACTIVE: i64 = 4;

const PARAM_ENUM_FORMAT: u32 = 3;
const PARAM_FORMAT: u32 = 4;
const PARAM_BUFFERS: u32 = 5;
const PARAM_META: u32 = 6;
const PARAM_IO: u32 = 7;
const PARAM_ENUM_PORT_CONFIG: u32 = 10;
const PARAM_PORT_CONFIG: u32 = 11;
const OBJECT_FORMAT: u32 = 0x40003;
const OBJECT_BUFFERS: u32 = 0x40004;
const OBJECT_META: u32 = 0x40005;
const OBJECT_IO: u32 = 0x40006;
const OBJECT_PORT_CONFIG: u32 = 0x40008;
const MEDIA_TYPE: u32 = 1;
const MEDIA_SUBTYPE: u32 = 2;
const AUDIO: u32 = 1;
const VIDEO: u32 = 2;
const RAW: u32 = 1;
const DSP: u32 = 2;
const AUDIO_FORMAT: u32 = 0x10001;
const AUDIO_CHANNELS: u32 = 0x10004;
const AUDIO_POSITION: u32 = 0x10005;
const VIDEO_FORMAT: u32 = 0x20001;
const VIDEO_SIZE: u32 = 0x20003;
const VIDEO_RATE: u32 = 0x20004;
const VIDEO_MAX_RATE: u32 = 0x20005;
const F32_LE: u32 = 283;
const F32_PLANAR: u32 = 518;
const IO_BUFFERS: u32 = 1;
const IO_ASYNC_BUFFERS: u32 = 10;
const READ: i64 = 2;
const WRITE: i64 = 4;
const META_HEADER: u32 = 1;
const META_CROP: u32 = 2;
const META_DAMAGE: u32 = 3;
const META_BUSY: u32 = 7;

let POSITIONS: u32[8] = [3, 4, 5, 6, 7, 8, 12, 13];   // FL FR FC LFE SL SR RL RR
let POSITION_NAMES: u8[..4][8] = ["FL", "FR", "FC", "LFE", "SL", "SR", "RL", "RR"];

fn position_id(channels: i64, i: i64) -> u32 { if channels == 1 { 2 } else { POSITIONS[i] } }

struct Properties { count: i64 = 0, body: u8[>..] = [] }
fn add(p: Properties&, key: const u8[:], value: const u8[:]) {
    p.count += 1;
    write_string(p.body, key);
    write_string(p.body, value);
}

fn capture_video(c: Connection&, s: Stream&, request: VideoRequest) -> bool {
    s.audio = false;
    s.channels = 1;
    s.max_rate = request.max_rate;
    var p = Properties {};
    add(p, "media.type", "Video");
    add(p, "media.class", "Stream/Input/Video");
    add(p, "media.role", "Screen");
    return create(c, s, p, request.name, request.target);
}

fn capture_audio(c: Connection&, s: Stream&, request: AudioRequest) -> bool {
    if request.channels < 1 || request.channels > MAX_CHANNELS {
        set_error(c, "audio capture takes 1 to 8 channels");
        return false;
    }
    s.audio = true;
    s.channels = request.channels;
    var p = Properties {};
    add(p, "media.type", "Audio");
    add(p, "media.class", "Stream/Input/Audio");
    add(p, "media.role", "Production");
    if request.playback { add(p, "stream.capture.sink", "true"); }
    return create(c, s, p, request.name, request.target);
}

fn create(c: Connection&, s: Stream&, p: Properties&, name: const u8[:], target: const u8[:]) -> bool {
    add(p, "media.category", "Capture");
    add(p, "node.name", name);
    add(p, "media.name", name);
    add(p, "node.autoconnect", "true");
    add(p, "node.want-driver", "true");
    // The graph then never waits for us, so that a slow program here does not
    // make the rest of the desktop stutter. Servers before 1.2 ignore it.
    add(p, "node.async", "true");
    add(p, "stream.is-live", "true");
    if target.len > 0 {
        // Without these the session manager may quietly capture something
        // else when the chosen source goes away.
        add(p, "target.object", target);
        add(p, "node.dont-reconnect", "true");
        add(p, "node.dont-fallback", "true");
    }
    // Nothing from an earlier capture may show up in this one.
    s.samples.clear();
    s.node = -1;
    s.rate = 0;
    s.format = 0;
    s.width = 0;
    s.height = 0;
    s.frames = 0;
    s.dropped = 0;
    s.id = new_id(c);
    var b: u8[>..] = [];
    let outer = begin_struct(b);
    write_string(b, "client-node");
    write_string(b, "PipeWire:Interface:ClientNode");
    write_int(b, 5);
    let props = begin_struct(b);
    write_int(b, p.count);
    b.append(p.body);
    end(b, props);
    write_int(b, s.id);
    end(b, outer);
    send_message(c, CORE, CORE_CREATE_OBJECT, b);
    send_node(c, s, p);
    if !s.audio { send_port(c, s, 0, false); }
    return flush(c);
}

fn send_node(c: Connection&, s: const Stream&, p: const Properties&) {
    var b: u8[>..] = [];
    let outer = begin_struct(b);
    write_int(b, 3);   // both the params and the info below
    write_int(b, if s.audio { 3 } else { 1 });
    if s.audio {
        let o = begin_object(b, OBJECT_FORMAT, PARAM_ENUM_FORMAT);
        write_key(b, MEDIA_TYPE);
        write_id(b, AUDIO);
        write_key(b, MEDIA_SUBTYPE);
        write_id(b, RAW);
        write_key(b, AUDIO_FORMAT);
        write_id(b, F32_LE);
        write_key(b, AUDIO_CHANNELS);
        write_int(b, s.channels);
        write_key(b, AUDIO_POSITION);
        let list = begin_array(b, POD_ID, 4);
        for i in s.channels { put_u32(b, position_id(s.channels, i)); }
        end(b, list);
        end(b, o);
        // One port for each channel, called "dsp". The session manager waits
        // for an answer to both questions before it creates any links.
        for id in [PARAM_ENUM_PORT_CONFIG, PARAM_PORT_CONFIG] {
            let config = begin_object(b, OBJECT_PORT_CONFIG, id);
            write_key(b, 1);
            write_id(b, 0);   // input
            write_key(b, 2);
            write_id(b, 3);   // dsp
            write_key(b, 3);
            write_bool(b, false);
            write_key(b, 4);
            write_bool(b, false);
            end(b, config);
        }
    } else { write_video_formats(b, s); }
    let info = begin_struct(b);
    write_int(b, s.channels);
    write_int(b, 0);
    write_long(b, 7);
    write_long(b, if s.audio { 41 } else { 1 });   // realtime, takes a port config, needs one
    write_int(b, p.count);
    b.append(p.body);
    write_int(b, if s.audio { 3 } else { 1 });
    write_id(b, PARAM_ENUM_FORMAT);
    write_int(b, READ);
    if s.audio {
        write_id(b, PARAM_ENUM_PORT_CONFIG);
        write_int(b, READ);
        write_id(b, PARAM_PORT_CONFIG);
        write_int(b, READ | WRITE);
    }
    end(b, info);
    end(b, outer);
    send_message(c, s.id, NODE_UPDATE, b);
}

// Clears the "needs a port config" flag. The server never starts a node that
// still has it.
fn send_configured(c: Connection&, s: const Stream&) {
    var b: u8[>..] = [];
    let outer = begin_struct(b);
    write_int(b, 2);    // only the info
    write_int(b, 0);
    let info = begin_struct(b);
    write_int(b, s.channels);
    write_int(b, 0);
    write_long(b, 1);   // only the flags
    write_long(b, 9);
    write_int(b, 0);
    write_int(b, 0);
    end(b, info);
    end(b, outer);
    send_message(c, s.id, NODE_UPDATE, b);
}

fn write_video_formats(b: u8[>..]&, s: const Stream&) {
    let o = begin_object(b, OBJECT_FORMAT, PARAM_ENUM_FORMAT);
    write_key(b, MEDIA_TYPE);
    write_id(b, VIDEO);
    write_key(b, MEDIA_SUBTYPE);
    write_id(b, RAW);
    write_key(b, VIDEO_FORMAT);
    let formats = begin_choice(b, CHOICE_ENUM, POD_ID, 4);
    for f in [BGRX, BGRX, BGRA, RGBX, RGBA] { put_u32(b, f); }
    end(b, formats);
    write_key(b, VIDEO_SIZE);
    let size = begin_choice(b, CHOICE_RANGE, POD_RECTANGLE, 8);
    for n in [1920 as u32, 1080, 1, 1, 16384, 16384] { put_u32(b, n); }
    end(b, size);
    // Screens have no fixed rate, which is written as 0/1.
    write_key(b, VIDEO_RATE);
    let rate = begin_choice(b, CHOICE_RANGE, POD_FRACTION, 8);
    for n in [0 as u32, 1, 0, 1, 1000, 1] { put_u32(b, n); }
    end(b, rate);
    if s.max_rate > 0 {
        let top = s.max_rate as! u32;
        write_key(b, VIDEO_MAX_RATE);
        let limit = begin_choice(b, CHOICE_RANGE, POD_FRACTION, 8);
        for n in [top, 1, 1, 1, top, 1] { put_u32(b, n); }
        end(b, limit);
    }
    end(b, o);
}

// Describes one input port. Once a format is agreed this also says which
// buffers we can take.
fn send_port(c: Connection&, s: Stream&, port: i64, agreed: bool) {
    var params: u8[>..] = [];
    var count: i64 = 0;
    if s.audio { write_channel_format(params, PARAM_ENUM_FORMAT); } else { write_video_formats(params, s); }
    count += 1;
    let io = begin_object(params, OBJECT_IO, PARAM_IO);
    write_key(params, 1);
    write_id(params, IO_BUFFERS);
    write_key(params, 2);
    write_int(params, 8);
    end(params, io);
    let double_io = begin_object(params, OBJECT_IO, PARAM_IO);
    write_key(params, 1);
    write_id(params, IO_ASYNC_BUFFERS);
    write_key(params, 2);
    write_int(params, 16);
    end(params, double_io);
    count += 2;
    write_meta(params, META_HEADER, 32, 32);
    count += 1;
    if !s.audio {
        write_meta(params, META_BUSY, 8, 8);
        count += 1;
        write_meta(params, META_CROP, 16, 16);
        write_meta(params, META_DAMAGE, 16, 16 * 16);
        count += 2;
    }
    if agreed {
        if s.audio { write_channel_format(params, PARAM_FORMAT); } else { write_agreed_video(params, s); }
        write_buffers(params, s);
        count += 2;
    }
    var p = Properties {};
    var name: u8[>..] = [];
    if s.audio {
        let channel: const u8[:] = if s.channels == 1 { "MONO" } else { POSITION_NAMES[port][..] };
        format(name, "input_", channel);
        add(p, "format.dsp", "32 bit float mono audio");
        add(p, "audio.channel", channel);
    } else { name.append("input_0"); }
    add(p, "port.name", name);
    s.port_updates += 1;
    let serial = s.port_updates & 1;   // a changed bit makes the server look again
    let on = if agreed { READ } else { 0 };

    var b: u8[>..] = [];
    let outer = begin_struct(b);
    write_int(b, 0);
    write_int(b, port);
    write_int(b, 3);
    write_int(b, count);
    b.append(params);
    let info = begin_struct(b);
    write_long(b, 15);
    write_long(b, 0);
    write_int(b, 0);
    write_int(b, 1);
    write_int(b, p.count);
    b.append(p.body);
    write_int(b, 5);
    write_id(b, PARAM_ENUM_FORMAT);
    write_int(b, READ);
    write_id(b, PARAM_META);
    write_int(b, READ);
    write_id(b, PARAM_IO);
    write_int(b, READ);
    write_id(b, PARAM_FORMAT);
    write_int(b, WRITE | on | serial);
    write_id(b, PARAM_BUFFERS);
    write_int(b, on | serial);
    end(b, info);
    end(b, outer);
    send_message(c, s.id, PORT_UPDATE, b);
}

fn write_channel_format(b: u8[>..]&, id: u32) {
    let o = begin_object(b, OBJECT_FORMAT, id);
    write_key(b, MEDIA_TYPE);
    write_id(b, AUDIO);
    write_key(b, MEDIA_SUBTYPE);
    write_id(b, DSP);
    write_key(b, AUDIO_FORMAT);
    write_id(b, F32_PLANAR);
    end(b, o);
}
fn write_agreed_video(b: u8[>..]&, s: const Stream&) {
    let o = begin_object(b, OBJECT_FORMAT, PARAM_FORMAT);
    write_key(b, MEDIA_TYPE);
    write_id(b, VIDEO);
    write_key(b, MEDIA_SUBTYPE);
    write_id(b, RAW);
    write_key(b, VIDEO_FORMAT);
    write_id(b, s.format);
    write_key(b, VIDEO_SIZE);
    write_pair(b, POD_RECTANGLE, s.width as u32, s.height as u32);
    end(b, o);
}
fn write_meta(b: u8[>..]&, kind: u32, least: u32, most: u32) {
    let o = begin_object(b, OBJECT_META, PARAM_META);
    write_key(b, 1);
    write_id(b, kind);
    write_key(b, 2);
    if least == most { write_int(b, most); }
    else {
        let range = begin_choice(b, CHOICE_RANGE, POD_INT, 4);
        for n in [most, least, most] { put_u32(b, n); }
        end(b, range);
    }
    end(b, o);
}
fn write_buffers(b: u8[>..]&, s: const Stream&) {
    let o = begin_object(b, OBJECT_BUFFERS, PARAM_BUFFERS);
    write_key(b, 1);   // how many
    let count = begin_choice(b, CHOICE_RANGE, POD_INT, 4);
    if s.audio { for n in [2 as u32, 1, 32] { put_u32(b, n); } }
    else { for n in [6 as u32, 2, 32] { put_u32(b, n); } }
    end(b, count);
    write_key(b, 2);   // memory blocks in each
    write_int(b, 1);
    write_key(b, 3);   // bytes
    let least: u32 = if s.audio { 64 } else { (s.width * s.height * 4) as u32 };
    let size = begin_choice(b, CHOICE_RANGE, POD_INT, 4);
    for n in [if s.audio { 32768 as u32 } else { least }, least, 2147483647] { put_u32(b, n); }
    end(b, size);
    // Only memory that can be mapped, so no DMA-BUFs: plain or a memfd.
    write_key(b, 6);
    let kinds = begin_choice(b, CHOICE_FLAGS, POD_INT, 4);
    put_u32(b, (1 << 1) | (1 << 2));
    end(b, kinds);
    end(b, o);
}

// ---- Events ----

// Handles a message for the stream. False if capturing cannot go on.
fn handle_stream(c: Connection&, s: Stream&, m: Message&) -> bool {
    if handle_core(c, m) { return true; }
    var r = open_message(m.body);
    if m.id == CORE {
        if m.op == ON_ERROR {
            let id = read_int(r);
            let _ = read_int(r);
            let code = read_int(r);
            let text = read_string(r);
            if id != s.id && id != CORE { return true; }
            var why: u8[>..] = [];
            format(why, "the server refused: ", text, " (errno ", -code, ")");
            set_error(c, why);
            return false;
        }
        if m.op == ON_BOUND_PROPS {
            let id = read_int(r);
            let global = read_int(r);
            if r.ok && id == s.id { s.node = global; }
        }
        // RemoveId: the server destroyed our node, as asked by someone else.
        if m.op == 4 && read_int(r) == s.id {
            set_error(c, "the capture was ended by the server");
            return false;
        }
        return true;
    }
    if m.id != s.id { return true; }
    let problem = stream_event(c, s, m, r);
    if problem.len > 0 { refuse(c, s, problem); }
    return true;
}

// Tells the server that its last request to us failed.
fn refuse(c: Connection&, s: const Stream&, why: const u8[:]) {
    var b: u8[>..] = [];
    let mark = begin_struct(b);
    write_int(b, s.id);
    write_int(b, c.sequence);
    write_int(b, -22);
    write_string(b, why);
    end(b, mark);
    send_message(c, CORE, CORE_ERROR, b);
}

fn stream_event(c: Connection&, s: Stream&, m: Message&, r: Reader&) -> const u8[:] {
    let op = m.op;
    if op == 0 {   // Transport
        let wake = take_fd(m, read_fd(r));
        let done = take_fd(m, read_fd(r));
        let id = read_int(r);
        let offset = read_int(r);
        let size = read_int(r);
        sys_close(s.wake_fd);
        sys_close(s.done_fd);
        s.wake_fd = wake;
        s.done_fd = done;
        sys_unmap(s.activation);
        if !r.ok || size < 560 { return "bad transport"; }
        let map, ok = map_memory(c, id, offset, size, true);
        if !ok { return "cannot map the activation record"; }
        s.activation = map;
        var b: u8[>..] = [];
        let mark = begin_struct(b);
        write_bool(b, true);
        end(b, mark);
        send_message(c, s.id, SET_ACTIVE, b);
    } else if op == 1 {   // SetParam
        let id = read_id(r);
        if r.ok && id == PARAM_PORT_CONFIG && s.audio {
            for port in s.channels { send_port(c, s, port, false); }
            send_configured(c, s);
        }
    } else if op == 2 {   // SetIO
        let kind = read_id(r);
        let id = read_int(r);
        let offset = read_int(r);
        let size = read_int(r);
        if r.ok && kind == 7 {
            sys_unmap(s.position);
            if id >= 0 && size >= 152 {
                let map, ok = map_memory(c, id, offset, size, false);
                if ok { s.position = map; }
            }
        }
    } else if op == 4 {   // Command
        let command = next_value(r);
        if object_type(command) == 0x30002 {
            let id = object_id(command);
            if id == 2 {
                s.running = true;
                for i in s.mixes.len {
                    let io = io_area(s, s.mixes[i]);
                    if io != 0 { store32(io, NEED_DATA); }
                }
            } else if id < 2 { s.running = false; }
        }
    } else if op == 7 { return set_port_param(c, s, r); }
    else if op == 8 { return use_buffers(c, s, r); }
    else if op == 9 {   // PortSetIO
        let _ = read_int(r);
        let port = read_int(r);
        let mix = read_int(r);
        let kind = read_id(r);
        let id = read_int(r);
        let offset = read_int(r);
        let size = read_int(r);
        if !r.ok || (kind != IO_BUFFERS && kind != IO_ASYNC_BUFFERS) { return ""; }
        let i = find_mix(s, port, mix, true);
        let double = kind == IO_ASYNC_BUFFERS;
        // Clearing one kind must not undo the other.
        if id < 0 && s.mixes[i].double != double { return ""; }
        sys_unmap(s.mixes[i].io);
        if id >= 0 && size >= (if double { 16 } else { 8 }) {
            s.mixes[i].double = double;
            let map, ok = map_memory(c, id, offset, size, true);
            if !ok { return "cannot map the io area"; }
            s.mixes[i].io = map;
        }
    } else if op == 10 {   // SetActivation
        let node = read_int(r);
        let fd = take_fd(m, read_fd(r));
        let id = read_int(r);
        let offset = read_int(r);
        let size = read_int(r);
        if id < 0 || !r.ok {
            sys_close(fd);
            for i in s.targets.len {
                if s.targets[i].node == node { drop_target(s, i); break; }
            }
            return "";
        }
        let map, ok = map_memory(c, id, offset, size, true);
        if !ok || size < 560 { sys_close(fd); return "cannot map a peer's activation record"; }
        s.targets.push(Target { node: node, fd: fd, map: map });
    } else if op == 11 {   // PortSetMixInfo
        let _ = read_int(r);
        let port = read_int(r);
        let mix = read_int(r);
        let peer = read_int(r);
        if !r.ok { return ""; }
        if peer >= 0 { let _ = find_mix(s, port, mix, true); }
        else {
            clear_buffers(s, port, mix);
            let i = find_mix(s, port, mix, false);
            if i >= 0 {
                sys_unmap(s.mixes[i].io);
                s.mixes.swap_remove(i);
            }
        }
    }
    return "";
}

fn drop_target(s: Stream&, i: i64) {
    sys_close(s.targets[i].fd);
    sys_unmap(s.targets[i].map);
    s.targets.swap_remove(i);
}

fn find_mix(s: Stream&, port: i64, id: i64, add: bool) -> i64 {
    for &m, i in s.mixes { if m.port == port && m.id == id { return i; } }
    if !add { return -1; }
    s.mixes.push(Mix { port: port, id: id });
    return s.mixes.len - 1;
}

fn set_port_param(c: Connection&, s: Stream&, r: Reader&) -> const u8[:] {
    let _ = read_int(r);
    let port = read_int(r);
    let id = read_id(r);
    let _ = read_int(r);
    let param = next_value(r);
    if !r.ok || id != PARAM_FORMAT || port < 0 || port >= s.channels { return ""; }
    for i in s.mixes.len {
        if s.mixes[i].port == port { clear_buffers(s, port, s.mixes[i].id); }
    }
    if param.tag == POD_NONE {
        if !s.audio { s.format = 0; }
        send_port(c, s, port, false);
        return "";
    }
    if s.audio {
        let format, ok = word_of(property(param, AUDIO_FORMAT), POD_ID);
        if !ok || format != F32_PLANAR { return "unsupported audio format"; }
    } else {
        let format, ok = word_of(property(param, VIDEO_FORMAT), POD_ID);
        let width, height, sized = pair_of(property(param, VIDEO_SIZE), POD_RECTANGLE);
        if !ok || !sized || !(format == BGRX || format == BGRA || format == RGBX || format == RGBA)
            || width == 0 || height == 0 || width > 16384 || height > 16384 { return "unsupported video format"; }
        s.format = format;
        s.width = width;
        s.height = height;
    }
    send_port(c, s, port, true);
    return "";
}

fn clear_buffers(s: Stream&, port: i64, mix: i64) {
    // A frame in this memory is gone, also for a caller that still has it.
    if s.fresh.port == port && s.fresh.mix == mix { drop_fresh(s); }
    if s.lent.port == port && s.lent.mix == mix { drop_lent(s); }
    var i: i64 = 0;
    while i < s.buffers.len {
        if s.buffers[i].port == port && s.buffers[i].mix == mix {
            sys_unmap(s.buffers[i].info);
            sys_unmap(s.buffers[i].data);
            s.buffers.swap_remove(i);
        } else { i += 1; }
    }
    for &m in s.mixes { if m.port == port && m.id == mix { m.empty.clear(); } }
}

fn drop_fresh(s: Stream&) {
    var h = s.fresh;
    let_go(s, h);
    s.fresh = h;
}
fn drop_lent(s: Stream&) {
    var h = s.lent;
    let_go(s, h);
    s.lent = h;
}

fn use_buffers(c: Connection&, s: Stream&, r: Reader&) -> const u8[:] {
    let _ = read_int(r);
    let port = read_int(r);
    let mix = read_int(r);
    let _ = read_int(r);
    let count = read_int(r);
    if !r.ok || count > 64 { return "bad buffers"; }
    clear_buffers(s, port, mix);
    let problem = add_buffers(c, s, r, port, mix, count);
    if problem.len > 0 { clear_buffers(s, port, mix); }
    return problem;
}
fn add_buffers(c: Connection&, s: Stream&, r: Reader&, port: i64, mix: i64, count: i64) -> const u8[:] {
    for index in count {
        let id = read_int(r);
        let offset = read_int(r);
        let size = read_int(r);
        let metas = read_int(r);
        if !r.ok { return "bad buffers"; }
        let info, ok = map_memory(c, id, offset, size, true);
        if !ok { return "cannot map a buffer"; }
        s.buffers.push(Buffer { port: port, mix: mix, index: index as u32, info: info });
        let last = s.buffers.len - 1;
        var at: i64 = 0;
        for i in metas {
            let kind = read_id(r);
            let length = read_int(r);
            if !r.ok || length < 0 || length > size - at { return "bad buffer metadata"; }
            let here = info.at + at as u64;
            if kind == META_HEADER && length >= 32 { s.buffers[last].header = here; }
            else if kind == META_CROP && length >= 16 { s.buffers[last].crop = here; }
            else if kind == META_BUSY && length >= 8 { s.buffers[last].busy = here; }
            else if kind == META_DAMAGE {
                s.buffers[last].damage = here;
                s.buffers[last].damage_count = length / 16;
            }
            at += (length + 7) & ~7;
        }
        let blocks = read_int(r);
        if !r.ok || blocks < 1 || at + 16 > size { return "bad buffer layout"; }
        s.buffers[last].chunk = info.at + at as u64;
        for i in blocks {
            let kind = read_id(r);
            let data = read_int(r);
            let _ = read_int(r);
            let start = read_int(r);
            let length = read_int(r);
            if !r.ok || length < 0 { return "bad buffer data"; }
            if i > 0 { continue; }
            if kind == 1 {   // inside the memory mapped above
                if data < 0 || data > size || length > size - data { return "bad buffer data"; }
                s.buffers[last].data_at = info.at + data as u64;
            } else if kind == 4 {   // other memory that the server announced
                let map, mapped = map_memory(c, data, start, length, false);
                if !mapped { return "cannot map a buffer's data"; }
                s.buffers[last].data = map;
                s.buffers[last].data_at = map.at;
            } else { return "unsupported buffer memory"; }
            s.buffers[last].size = length;
        }
    }
    return "";
}

// ---- Cycles ----

// The start of PipeWire's activation record. It is not a stable interface,
// but these offsets have been the same from 0.3.19 to 1.6.12.
const STATUS: u64 = 0;
const STATE_STATUS: u64 = 8;
const PENDING: u64 = 16;
const SIGNAL_TIME: u64 = 32;
const AWAKE_TIME: u64 = 40;
const FINISH_TIME: u64 = 48;
const SERVER_VERSION: u64 = 544;
// In the position area.
const CLOCK_RATE: u64 = 84;
const CLOCK_DURATION: u64 = 96;
const CLOCK_CYCLE: u64 = 148;

const NOT_TRIGGERED: u32 = 0;
const TRIGGERED: u32 = 1;
const AWAKE: u32 = 2;
const FINISHED: u32 = 3;

const NEED_DATA: u32 = 1;
const HAVE_DATA: u32 = 2;

// Takes part in one cycle of the graph.
fn run_cycle(s: Stream&) {
    if sys_take_event(s.wake_fd) == 0 || s.activation.at == 0 { return; }
    let a = s.activation.at;
    if !swap32(a + STATUS, TRIGGERED, AWAKE) { return; }
    store64(a + AWAKE_TIME, clock_ns() as u64);
    if s.running { if s.audio { take_audio(s); } else { take_video(s); } }
    store32(a + STATE_STATUS, NEED_DATA | HAVE_DATA);
    let now = clock_ns() as u64;
    let awake = swap32(a + STATUS, AWAKE, FINISHED);
    store64(a + FINISH_TIME, now);
    // Nobody waits for an asynchronous node.
    if !awake || load32(a + SERVER_VERSION) >= 1 { return; }
    for &t in s.targets {
        if subtract32(t.map.at + PENDING, 1) != 0 { continue; }
        // Older servers leave the status alone between cycles.
        if load32(t.map.at + SERVER_VERSION) == 0 { store32(t.map.at + STATUS, TRIGGERED); }
        else if !swap32(t.map.at + STATUS, NOT_TRIGGERED, TRIGGERED) { continue; }
        store64(t.map.at + SIGNAL_TIME, now);
        sys_signal_event(t.fd);
    }
}

fn io_area(s: const Stream&, m: const Mix&) -> u64 {
    if !m.double || m.io.at == 0 { return m.io.at; }
    if s.position.at == 0 { return 0; }
    return m.io.at + ((load32(s.position.at + CLOCK_CYCLE) & 1) * 8) as u64;
}

fn find_buffer(s: const Stream&, port: i64, mix: i64, index: u32) -> i64 {
    for &b, i in s.buffers { if b.index == index && b.port == port && b.mix == mix { return i; } }
    return -1;
}

// A source reuses its buffers in turn, whether we are done with them or not.
// Only this counter tells it to leave one alone. It is shared with everyone
// else who captures the same source, so each hold must also be let go.
fn hold(s: Stream&, h: Holding) {
    let i = find_buffer(s, h.port, h.mix, h.index);
    if i >= 0 && s.buffers[i].busy != 0 { let _ = add32(s.buffers[i].busy + 4, 1); }
}
fn let_go(s: Stream&, h: Holding&) {
    if !h.active { return; }
    h.active = false;
    let i = find_buffer(s, h.port, h.mix, h.index);
    if i >= 0 && s.buffers[i].busy != 0 { let _ = subtract32(s.buffers[i].busy + 4, 1); }
}

// Each buffer is on the list once, even if the source sends it twice.
fn put_empty(m: Mix&, index: u32) {
    for e in m.empty { if e == index { return; } }
    if m.empty.len < m.empty.cap { m.empty.push(index); }
}

fn give_back(s: Stream&, h: Holding&) {
    if h.active {
        for &m in s.mixes {
            if m.port == h.port && m.id == h.mix { put_empty(m, h.index); }
        }
    }
    let_go(s, h);
}

fn take_video(s: Stream&) {
    for i in s.mixes.len {
        let io = io_area(s, s.mixes[i]);
        if io == 0 { continue; }
        let status = load32(io);
        var index = load32(io + 4);
        if status == HAVE_DATA {
            let b = find_buffer(s, 0, s.mixes[i].id, index);
            if b >= 0 {
                let now = Holding { active: true, port: 0, mix: s.mixes[i].id, index: index };
                var frame = Frame {};
                if read_frame(s, s.buffers[b], frame) {
                    if s.fresh.active { s.dropped += 1; }
                    var old = s.fresh;
                    give_back(s, old);
                    s.fresh.active = false;
                    s.frames += 1;
                    frame.number = s.frames;
                    s.frame = frame;
                    s.fresh = now;
                    s.fresh.number = s.frames;
                    hold(s, now);
                } else { put_empty(s.mixes[i], index); }
            }
        }
        if status != NEED_DATA || index == NO_ID {
            index = NO_ID;
            if s.mixes[i].empty.len > 0 { index = s.mixes[i].empty.pop(); }
            store32(io + 4, index);
            store32(io, NEED_DATA);
        }
    }
}

// Describes the frame in a buffer. False if it holds no usable picture. The
// source writes these numbers, so nothing in them is trusted.
fn read_frame(s: const Stream&, b: const Buffer&, f: Frame&) -> bool {
    if b.size <= 0 { return false; }
    let offset = (load32(b.chunk) as i64) % b.size;
    let size = min(load32(b.chunk + 4) as i64, b.size - offset);
    var stride = load32(b.chunk + 8) as! i32 as i64;
    if stride == 0 { stride = s.width * 4; }
    if size == 0 || load32(b.chunk + 12) & 1 != 0 { return false; }
    if stride < s.width * 4 || stride * (s.height - 1) + s.width * 4 > size { return false; }
    if b.header != 0 {
        if load32(b.header) & 2 != 0 { return false; }   // corrupted
        f.pts = load64(b.header + 8) as! i64;
        f.sequence = load64(b.header + 24) as! i64;
    }
    f.format = s.format;
    f.width = s.width;
    f.height = s.height;
    f.stride = stride;
    f.at = b.data_at + offset as u64;
    let whole = Rect { width: s.width, height: s.height };
    f.crop = whole;
    if b.crop != 0 {
        let crop = clipped(read_rect(b.crop), whole);
        if crop.width > 0 { f.crop = crop; }
    }
    for i in min(b.damage_count, 16) {
        let r = read_rect(b.damage + (i * 16) as u64);
        if r.width == 0 || r.height == 0 { break; }
        let part = clipped(r, whole);
        if part.width > 0 { f.damage.push(part); }
    }
    return true;
}
fn read_rect(at: u64) -> Rect {
    return Rect { x: load32(at) as! i32, y: load32(at + 4) as! i32, width: load32(at + 8), height: load32(at + 12) };
}
fn clipped(r: Rect, to: Rect) -> Rect {
    let x = clamp(r.x, 0, to.width);
    let y = clamp(r.y, 0, to.height);
    let right = clamp(r.x + r.width, x, to.width);
    let bottom = clamp(r.y + r.height, y, to.height);
    if right == x || bottom == y { return Rect {}; }
    return Rect { x: x, y: y, width: right - x, height: bottom - y };
}

fn take_audio(s: Stream&) {
    var length: i64 = 0;
    if s.position.at != 0 {
        s.rate = load32(s.position.at + CLOCK_RATE);
        length = clamp(load64(s.position.at + CLOCK_DURATION) as! i64, 0, 65536);
    }
    if length == 0 { return; }
    let start = s.samples.len;
    s.samples.resize(start + length * s.channels, 0.0);
    for port in s.channels {
        // Several sources can feed one port, and then their sum is the sound.
        for i in s.mixes.len {
            let io = io_area(s, s.mixes[i]);
            if s.mixes[i].port != port || io == 0 { continue; }
            if load32(io) == HAVE_DATA {
                let b = find_buffer(s, port, s.mixes[i].id, load32(io + 4));
                if b >= 0 { add_channel(s, s.buffers[b], start + port, length); }
            }
            store32(io, NEED_DATA);
        }
    }
}
fn add_channel(s: Stream&, b: Buffer, start: i64, length: i64) {
    if b.size <= 0 || load32(b.chunk + 12) & 2 != 0 { return; }   // marked as silence
    let offset = (load32(b.chunk) as i64) % b.size;
    let n = min(min(load32(b.chunk + 4) as i64, b.size - offset) / 4, length);
    if s.channel.len < n { s.channel.resize(n, 0.0); }
    load_floats(s.channel[..n], b.data_at + offset as u64);
    var at = start;
    for v in s.channel[..n] {
        s.samples[at] += v;
        at += s.channels;
    }
}

// ---- For callers ----

// Handles whatever happens on the connection and in the graph, waiting up to
// `ms` for something to do.
fn pump(c: Connection&, s: Stream&, ms: i64) -> bool {
    let fds: i32[2] = [c.fd, s.wake_fd];
    let ready = sys_wait(fds, ms);
    if ready < 0 { return ready == EINTR; }
    // A cycle comes first: the rest of the graph waits for it.
    if ready & 2 != 0 { run_cycle(s); }
    if ready & 1 != 0 {
        let open = receive(c);
        var m = Message {};
        var going = true;
        while going && next_message(c, m) {
            going = handle_stream(c, s, m);
            close_fds(m);
        }
        if !going || !open { return false; }
        if c.outgoing.len > 0 { return flush(c); }
    }
    return c.error.len == 0;
}

// Waits for the next video frame. If several arrived since the last call this
// gives the newest. The previous frame's pixels are no longer valid.
fn next_frame(c: Connection&, s: Stream&, frame: Frame&, timeout_ms: i64) -> Wait {
    var old = s.lent;
    give_back(s, old);
    s.lent.active = false;
    let deadline = clock_ns() + timeout_ms * 1000000;
    // Look once without waiting, so that a slow caller gets a new frame.
    if !pump(c, s, 0) { return Wait.Failed; }
    while !s.fresh.active {
        let left = (deadline - clock_ns() + 999999) / 1000000;
        if left <= 0 { return Wait.Timeout; }
        if !pump(c, s, left) { return Wait.Failed; }
    }
    s.lent = s.fresh;
    s.fresh.active = false;
    frame = s.frame;
    return Wait.Ready;
}

// Copies part of a frame, row after row without gaps. Pass `frame.crop` for
// the picture. False if the frame is no longer there, which can happen when
// the source changes size or does not support holding on to a buffer.
fn copy_frame(s: const Stream&, frame: const Frame&, area: Rect, out: u8[>..]&) -> bool {
    if !s.lent.active || frame.number != s.lent.number { return false; }
    let r = clipped(area, Rect { width: frame.width, height: frame.height });
    let row = r.width * 4;
    if out.len != row * r.height {
        out.clear();
        out.resize(row * r.height, 0);
    }
    let from = frame.at + (r.y * frame.stride + r.x * 4) as u64;
    if row == frame.stride { load_bytes(out, from); }
    else { for y in r.height { load_bytes(out[y * row..(y + 1) * row], from + (y * frame.stride) as u64); } }
    let i = find_buffer(s, s.lent.port, s.lent.mix, s.lent.index);
    if i < 0 { return false; }
    // A new number means that the source has begun to draw over it.
    return s.buffers[i].header == 0 || load64(s.buffers[i].header + 24) as! i64 == frame.sequence;
}

// Waits for sound and appends all of it: 32-bit floats, one for each channel
// in turn, `s.rate` for each channel a second. Call it often. Sound is lost
// while nobody calls, because the server does not wait.
fn next_audio(c: Connection&, s: Stream&, out: f32[>..]&, timeout_ms: i64) -> Wait {
    let deadline = clock_ns() + timeout_ms * 1000000;
    if !pump(c, s, 0) { return Wait.Failed; }
    while s.samples.len == 0 {
        let left = (deadline - clock_ns() + 999999) / 1000000;
        if left <= 0 { return Wait.Timeout; }
        if !pump(c, s, left) { return Wait.Failed; }
    }
    out.append(s.samples);
    s.samples.clear();
    return Wait.Ready;
}

// Ends the capture. The connection can then start another.
fn stop(c: Connection&, s: Stream&) {
    if s.id >= 0 && c.fd >= 0 {
        send_destroy(c, s.id);
        let _ = flush(c);
    }
    s.id = -1;
    s.running = false;
    drop_fresh(s);
    drop_lent(s);
    for i in s.buffers.len { sys_unmap(s.buffers[i].info); sys_unmap(s.buffers[i].data); }
    s.buffers.clear();
    for &m in s.mixes { sys_unmap(m.io); }
    s.mixes.clear();
    while s.targets.len > 0 { drop_target(s, s.targets.len - 1); }
    sys_unmap(s.activation);
    sys_unmap(s.position);
    sys_close(s.wake_fd);
    sys_close(s.done_fd);
    s.wake_fd = -1;
    s.done_fd = -1;
}
