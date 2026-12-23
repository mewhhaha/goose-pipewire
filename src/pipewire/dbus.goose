// The little of D-Bus that the desktop portal needs: log in to the session
// bus, call methods, and read replies, signals and their descriptors.
namespace pipewire;

import std;
import os;
import pipewire.sys;
import pipewire.pod;
import pipewire.connection;
import pipewire.registry;

const CALL: u8 = 1;
const REPLY: u8 = 2;
const FAILURE: u8 = 3;
const SIGNAL: u8 = 4;
const MAX_BUS_MESSAGE: i64 = 1 << 24;

root struct Bus {
    fd: i32 = -1,
    incoming: u8[>..<] = [],
    fds: i32[>..<] = [],
    serial: u32 = 0,
    name: u8[>..<] = [],      // ours on the bus, such as ":1.42"
    error: u8[..200] = [],
}

struct BusMessage {
    kind: u8 = 0,
    reply_to: u32 = 0,
    path: u8[..256] = [],
    interface: u8[..128] = [],
    member: u8[..64] = [],
    problem: u8[..128] = [],    // the name of an error
    sender: u8[..64] = [],
    signature: u8[..64] = [],
    fds: i32[..16] = [],
    body: u8[>..] = [],
}

fn bus_error(b: Bus&, text: const u8[:]) {
    if b.error.len == 0 { b.error = text[..min(text.len, 200)]; }
}

// ---- Values ----

fn pad_to(b: u8[>..]&, to: i64) { while b.len % to != 0 { b.push(0); } }
fn bus_u32(b: u8[>..]&, v: u32) { pad_to(b, 4); put_u32(b, v); }
fn bus_string(b: u8[>..]&, s: const u8[:]) {
    bus_u32(b, s.len as! u32);
    b.append(s);
    b.push(0);
}
fn bus_signature(b: u8[>..]&, s: const u8[:]) {
    b.push(s.len as! u8);
    b.append(s);
    b.push(0);
}
// Starts an entry of a dictionary with text keys, up to its value.
fn bus_entry(b: u8[>..]&, key: const u8[:], signature: const u8[:]) {
    pad_to(b, 8);
    bus_string(b, key);
    bus_signature(b, signature);
}
fn bus_begin_dictionary(b: u8[>..]&) -> i64 {
    bus_u32(b, 0);
    let mark = b.len - 4;
    pad_to(b, 8);
    return mark;
}
// The size leaves out the padding in front of the first entry.
fn bus_end_dictionary(b: u8[>..]&, mark: i64) {
    set_u32(b, mark, (b.len - ((mark + 4 + 7) & ~7)) as! u32);
}

// Reads values. Anything out of bounds makes `ok` false, and zeros follow.
struct BusReader { data: const u8[:], at: i64 = 0, ok: bool = true }

fn bus_skip(r: BusReader&, n: i64) -> i64 {
    if !r.ok || n < 0 || n > r.data.len - r.at { r.ok = false; return -1; }
    r.at += n;
    return r.at - n;
}
fn bus_align(r: BusReader&, to: i64) { let _ = bus_skip(r, (to - r.at % to) % to); }
fn read_u32(r: BusReader&) -> u32 {
    bus_align(r, 4);
    let at = bus_skip(r, 4);
    return if at < 0 { 0 } else { get_u32(r.data, at) };
}
fn read_bytes(r: BusReader&, n: i64) -> const u8[:] {
    let at = bus_skip(r, n + 1);
    if at < 0 { return ""; }
    return r.data[at..at + n];
}
fn read_text(r: BusReader&) -> const u8[:] { return read_bytes(r, read_u32(r) as i64); }
fn read_signature(r: BusReader&) -> const u8[:] {
    let at = bus_skip(r, 1);
    if at < 0 { return ""; }
    return read_bytes(r, r.data[at]);
}
// Enters an array and returns where it ends.
fn read_array(r: BusReader&, alignment: i64) -> i64 {
    let n = read_u32(r) as i64;
    bus_align(r, alignment);
    if n > r.data.len - r.at { r.ok = false; }
    return r.at + n;
}

// Skips one value of the type that starts at `i` in the signature, and
// returns where the next type starts.
recursive fn skip_value(r: BusReader&, signature: const u8[:], i: i64, depth: i64) -> i64 {
    if i >= signature.len || depth > 32 { r.ok = false; return signature.len; }
    let t = signature[i];
    if t == 'y' { let _ = bus_skip(r, 1); }
    else if t == 'n' || t == 'q' { bus_align(r, 2); let _ = bus_skip(r, 2); }
    else if t == 'b' || t == 'i' || t == 'u' || t == 'h' { let _ = read_u32(r); }
    else if t == 'x' || t == 't' || t == 'd' { bus_align(r, 8); let _ = bus_skip(r, 8); }
    else if t == 's' || t == 'o' { let _ = read_text(r); }
    else if t == 'g' { let _ = read_signature(r); }
    else if t == 'v' {
        let inner = read_signature(r);
        let _ = skip_value(r, inner, 0, depth + 1);
    } else if t == 'a' {
        let end = read_array(r, alignment_of(signature, i + 1));
        while r.ok && r.at < end {
            let before = r.at;
            let _ = skip_value(r, signature, i + 1, depth + 1);
            if r.at == before { r.ok = false; }   // an empty struct
        }
        return type_end(signature, i + 1);
    } else if t == '(' || t == '{' {
        bus_align(r, 8);
        var next = i + 1;
        while r.ok && next < signature.len && signature[next] != ')' && signature[next] != '}' {
            next = skip_value(r, signature, next, depth + 1);
        }
        return next + 1;
    } else { r.ok = false; }
    return i + 1;
}
fn alignment_of(signature: const u8[:], i: i64) -> i64 {
    if i >= signature.len { return 1; }
    let t = signature[i];
    if t == 'y' || t == 'g' || t == 'v' { return 1; }
    if t == 'n' || t == 'q' { return 2; }
    if t == 'x' || t == 't' || t == 'd' || t == '(' || t == '{' { return 8; }
    return 4;
}
fn type_end(signature: const u8[:], start: i64) -> i64 {
    var i = start;
    while i < signature.len && signature[i] == 'a' { i += 1; }
    var open: i64 = 0;
    while i < signature.len {
        if signature[i] == '(' || signature[i] == '{' { open += 1; }
        if signature[i] == ')' || signature[i] == '}' { open -= 1; }
        i += 1;
        if open <= 0 { break; }
    }
    return i;
}

// ---- The connection ----

fn hex_value(c: u8) -> i64 {
    if c >= '0' && c <= '9' { return (c - '0') as i64; }
    if c >= 'a' && c <= 'f' { return (c - 'a') as i64 + 10; }
    if c >= 'A' && c <= 'F' { return (c - 'A') as i64 + 10; }
    return 0;
}

// Finds the socket in an address such as "unix:path=/run/user/1000/bus,guid=..".
fn socket_of(address: const u8[:], path: u8[>..]&) -> bool {
    for part in ["unix:path=", "unix:abstract="] {
        if address.len <= part.len || address[..part.len] != part { continue; }
        if part.len > 10 { path.push(0); }
        var i = part.len;
        while i < address.len && address[i] != ',' && address[i] != ';' {
            if address[i] == '%' && i + 2 < address.len {
                path.push((hex_value(address[i + 1]) * 16 + hex_value(address[i + 2])) as! u8);
                i += 3;
            } else { path.push(address[i]); i += 1; }
        }
        return true;
    }
    return false;
}

fn bus_connect(b: Bus&, timeout_ms: i64) -> bool {
    var address: u8[>..] = [];
    var path: u8[>..] = [];
    if env("DBUS_SESSION_BUS_ADDRESS", address) && address.len > 0 {
        if !socket_of(address, path) { bus_error(b, "unsupported session bus address"); return false; }
    } else {
        if !env("XDG_RUNTIME_DIR", path) || path.len == 0 { bus_error(b, "there is no session bus"); return false; }
        path.append("/bus");
    }
    let fd = sys_connect(path);
    if fd < 0 { bus_error(b, "cannot connect to the session bus"); return false; }
    b.fd = fd as i32;
    let deadline = clock_ns() + timeout_ms * 1000000;
    // The user id is sent as the hexadecimal digits of its decimal digits.
    var id: u8[>..] = [];
    format(id, sys_uid());
    var hello: u8[>..] = [];
    hello.push(0);
    hello.append("AUTH EXTERNAL ");
    for d in id { hello.push('3'); hello.push(d); }
    hello.append("\r\n");
    if !bus_send(b, hello) || !expect_line(b, "OK ", deadline) { return false; }
    if !bus_send(b, "NEGOTIATE_UNIX_FD\r\n") || !expect_line(b, "AGREE_UNIX_FD", deadline) { return false; }
    if !bus_send(b, "BEGIN\r\n") { return false; }
    let serial = bus_call(b, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "Hello", "", "");
    var m = BusMessage {};
    while bus_next(b, m, deadline) {
        let mine = m.reply_to == serial;
        close_all(m);
        if mine {
            var r = BusReader { data: m.body };
            b.name.clear();
            b.name.append(read_text(r));
            if m.kind == REPLY && r.ok && b.name.len > 1 { return true; }
            bus_error(b, "the session bus refused us");
            return false;
        }
    }
    return false;
}

fn bus_close(b: Bus&) {
    sys_close(b.fd);
    b.fd = -1;
    for fd in b.fds { sys_close(fd); }
    b.fds.clear();
    b.incoming.clear();
}

fn bus_send(b: Bus&, data: const u8[:]) -> bool {
    var sent: i64 = 0;
    while sent < data.len {
        let n = sys_send(b.fd, data[sent..]);
        if n >= 0 { sent += n; }
        else if n == EAGAIN && wait_writable(b.fd) { continue; }
        else if n != EINTR { bus_error(b, "the session bus closed the connection"); return false; }
    }
    return true;
}

// Waits for more bytes. False at the deadline or if the connection failed.
fn bus_receive(b: Bus&, deadline: i64) -> bool {
    loop {
        let left = (deadline - clock_ns() + 999999) / 1000000;
        if left <= 0 { return false; }
        let fds: i32[1] = [b.fd];
        if sys_wait(fds, left) <= 0 { continue; }
        let old = b.incoming.len;
        b.incoming.resize(old + 65536, 0);
        let n = sys_receive(b.fd, b.incoming[old..], b.fds);
        b.incoming.resize(old + max(n, 0), 0);
        if n > 0 { return true; }
        if n != EINTR && n != EAGAIN { bus_error(b, "the session bus closed the connection"); return false; }
    }
}

fn expect_line(b: Bus&, start: const u8[:], deadline: i64) -> bool {
    loop {
        for i in b.incoming.len {
            if b.incoming[i] != '\n' { continue; }
            let good = i >= start.len && b.incoming[..start.len] == start;
            drop_front(b.incoming, i + 1);
            if !good { bus_error(b, "the session bus refused to log us in"); }
            return good;
        }
        if b.incoming.len > 4096 || !bus_receive(b, deadline) {
            bus_error(b, "the session bus did not answer");
            return false;
        }
    }
}

// Sends a method call and returns its serial, or 0 if that failed.
fn bus_call(b: Bus&, to: const u8[:], path: const u8[:], interface: const u8[:], member: const u8[:],
            signature: const u8[:], body: const u8[:]) -> u32 {
    b.serial += 1;
    var m: u8[>..] = ['l', CALL, 0, 1];
    put_u32(m, body.len as! u32);
    put_u32(m, b.serial);
    put_u32(m, 0);
    let start = m.len;
    bus_field(m, 1, "o", path);
    bus_field(m, 2, "s", interface);
    bus_field(m, 3, "s", member);
    bus_field(m, 6, "s", to);
    if signature.len > 0 {
        pad_to(m, 8);
        m.push(8);
        bus_signature(m, "g");
        bus_signature(m, signature);
    }
    set_u32(m, start - 4, (m.len - start) as! u32);
    pad_to(m, 8);
    m.append(body);
    return if bus_send(b, m) { b.serial } else { 0 };
}
fn bus_field(m: u8[>..]&, code: u8, signature: const u8[:], value: const u8[:]) {
    pad_to(m, 8);
    m.push(code);
    bus_signature(m, signature);
    bus_string(m, value);
}

// Waits for the next message. Its descriptors belong to the caller, who
// takes them out or closes them with `close_all`.
fn bus_next(b: Bus&, m: BusMessage&, deadline: i64) -> bool {
    loop {
        if b.incoming.len >= 16 {
            let body = get_u32(b.incoming, 4) as i64;
            let fields = get_u32(b.incoming, 12) as i64;
            let start = (16 + fields + 7) & ~7;
            if b.incoming[0] != 'l' || b.incoming[3] != 1 || body > MAX_BUS_MESSAGE || fields > MAX_BUS_MESSAGE {
                bus_error(b, "the session bus sent something unreadable");
                return false;
            }
            if b.incoming.len >= start + body {
                let ok = open_bus_message(b, m, fields, start, body);
                drop_front(b.incoming, start + body);
                if !ok { bus_error(b, "the session bus sent something unreadable"); }
                return ok;
            }
        }
        if !bus_receive(b, deadline) { return false; }
    }
}

fn open_bus_message(b: Bus&, m: BusMessage&, fields: i64, start: i64, body: i64) -> bool {
    m = BusMessage { kind: b.incoming[1] };
    var count: i64 = 0;
    var head: u8[>..] = [];
    head.append(b.incoming[..16 + fields]);
    var r = BusReader { data: head, at: 16 };
    while r.ok && r.at < r.data.len {
        bus_align(r, 8);
        let at = bus_skip(r, 1);
        let signature = read_signature(r);
        if at < 0 || !r.ok { return false; }
        let code = r.data[at];
        if signature == "s" || signature == "o" {
            let text = read_text(r);
            if code == 1 { clip(m.path, text); }
            else if code == 2 { clip(m.interface, text); }
            else if code == 3 { clip(m.member, text); }
            else if code == 4 { clip(m.problem, text); }
            else if code == 7 { clip(m.sender, text); }
        } else if code == 8 && signature == "g" { clip(m.signature, read_signature(r)); }
        else if code == 5 && signature == "u" { m.reply_to = read_u32(r); }
        else if code == 9 && signature == "u" { count = read_u32(r); }
        else { let _ = skip_value(r, signature, 0, 0); }
    }
    if !r.ok || count > m.fds.cap || count > b.fds.len { return false; }
    m.fds.append(b.fds[..count]);
    drop_front(b.fds, count);
    m.body.append(b.incoming[start..start + body]);
    return true;
}
fn close_all(m: BusMessage&) {
    for fd in m.fds { sys_close(fd); }
    m.fds.clear();
}
