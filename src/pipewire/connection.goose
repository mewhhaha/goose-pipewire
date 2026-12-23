// One connection to a PipeWire server: framing, descriptors and the core
// object that every client talks to first.
namespace pipewire;

import std;
import os;
import pipewire.sys;
import pipewire.pod;

const CORE: i64 = 0;
const CLIENT: i64 = 1;
const NO_ID: u32 = 0xffffffff;

// Methods and events, by object.
const CORE_HELLO: i64 = 1;
const CORE_SYNC: i64 = 2;
const CORE_PONG: i64 = 3;
const CORE_ERROR: i64 = 4;
const CORE_GET_REGISTRY: i64 = 5;
const CORE_CREATE_OBJECT: i64 = 6;
const CORE_DESTROY: i64 = 7;
const CLIENT_UPDATE_PROPERTIES: i64 = 2;
const ON_DONE: i64 = 1;
const ON_PING: i64 = 2;
const ON_ERROR: i64 = 3;
const ON_ADD_MEM: i64 = 6;
const ON_REMOVE_MEM: i64 = 7;
const ON_BOUND_PROPS: i64 = 8;

struct Memory { id: i64, fd: i32 }

root struct Connection {
    fd: i32 = -1,
    incoming: u8[>..<] = [],
    fds: i32[>..<] = [],          // received, not yet claimed by a message
    outgoing: u8[>..<] = [],
    memory: Memory[>..<] = [],    // shared memory the server announced
    sequence: i64 = 0,
    next_id: i64 = 2,
    generation: i64 = 0,          // of the server's registry, as last seen
    generation_sent: i64 = 0,
    done: i64 = -1,               // the last sync that came back
    error: u8[..200] = [],        // why the connection failed
}

struct Message {
    id: i64 = 0,
    op: i64 = 0,
    fds: i32[..64] = [],
    body: u8[>..] = [],
}

fn set_error(c: Connection&, text: const u8[:]) {
    if c.error.len == 0 { c.error = text[..min(text.len, 200)]; }
}

// Connects to `name`, a socket in the runtime directory or an absolute path.
// An empty name means the user's own server.
fn connect(c: Connection&, name: const u8[:], application: const u8[:]) -> bool {
    reset(c);
    var path: u8[>..] = [];
    var chosen: u8[>..] = [];
    chosen.append(name);
    if chosen.len == 0 && !env("PIPEWIRE_REMOTE", chosen) { chosen.append("pipewire-0"); }
    if chosen.len > 0 && chosen[0] != '/' {
        if !env("PIPEWIRE_RUNTIME_DIR", path) || path.len == 0 {
            if !env("XDG_RUNTIME_DIR", path) || path.len == 0 {
                set_error(c, "XDG_RUNTIME_DIR is not set");
                return false;
            }
        }
        path.push('/');
    }
    path.append(chosen);
    let fd = sys_connect(path);
    if fd < 0 {
        var why: u8[>..] = [];
        format(why, "cannot connect to ", path, " (errno ", -fd, ")");
        set_error(c, why);
        return false;
    }
    return connect_fd(c, fd as i32, application);
}

// Makes a connection that was used before as good as new.
fn reset(c: Connection&) {
    close(c);
    c.incoming.clear();
    c.outgoing.clear();
    c.sequence = 0;
    c.next_id = 2;
    c.generation = 0;
    c.generation_sent = 0;
    c.done = -1;
    c.error.clear();
}

// Takes over a socket that is already connected, such as the one that the
// desktop portal hands out for screen capture.
fn connect_fd(c: Connection&, fd: i32, application: const u8[:]) -> bool {
    reset(c);
    c.fd = fd;
    var b: u8[>..] = [];
    let hello = begin_struct(b);
    write_int(b, 4);
    end(b, hello);
    send_message(c, CORE, CORE_HELLO, b);
    b.clear();
    let outer = begin_struct(b);
    let props = begin_struct(b);
    var pid: u8[>..] = [];
    format(pid, sys_pid());
    write_int(b, 2);
    write_string(b, "application.name");
    write_string(b, application);
    write_string(b, "application.process.id");
    write_string(b, pid);
    end(b, props);
    end(b, outer);
    send_message(c, CLIENT, CLIENT_UPDATE_PROPERTIES, b);
    return flush(c);
}

// `c.error` stays readable until the next `connect`.
fn close(c: Connection&) {
    for m in c.memory { sys_close(m.fd); }
    c.memory.clear();
    for fd in c.fds { sys_close(fd); }
    c.fds.clear();
    sys_close(c.fd);
    c.fd = -1;
}

fn new_id(c: Connection&) -> i64 {
    c.next_id += 1;
    return c.next_id - 1;
}

// Queues one message. `flush` sends it.
fn send_message(c: Connection&, id: i64, op: i64, body: const u8[:]) {
    var footer: u8[>..] = [];
    if c.generation != c.generation_sent {
        c.generation_sent = c.generation;
        let outer = begin_struct(footer);
        write_id(footer, 0);
        let inner = begin_struct(footer);
        write_long(footer, c.generation);
        end(footer, inner);
        end(footer, outer);
    }
    let size = body.len + footer.len;
    assert(size < 1 << 24);
    var head: u8[>..] = [];
    put_u32(head, id as u32);
    put_u32(head, ((op as u32) << 24) | (size as u32));
    put_u32(head, c.sequence as! u32);
    put_u32(head, 0);
    c.sequence += 1;
    c.outgoing.append(head);
    c.outgoing.append(body);
    c.outgoing.append(footer);
}

// Sends what is queued. False once the connection has failed.
fn flush(c: Connection&) -> bool {
    var sent: i64 = 0;
    while sent < c.outgoing.len {
        let n = sys_send(c.fd, c.outgoing[sent..]);
        if n >= 0 { sent += n; }
        else if n == EAGAIN { if !wait_writable(c.fd) { break; } }
        else if n != EINTR { break; }
    }
    let all = sent == c.outgoing.len;
    c.outgoing.clear();
    if !all { set_error(c, "the server closed the connection"); }
    return all;
}

// Reads whatever has arrived. False once the connection has failed.
fn receive(c: Connection&) -> bool {
    loop {
        let old = c.incoming.len;
        c.incoming.resize(old + 65536, 0);
        let n = sys_receive(c.fd, c.incoming[old..], c.fds);
        c.incoming.resize(old + max(n, 0), 0);
        if n == EINTR { continue; }
        if n == EAGAIN { return true; }
        if n <= 0 {
            set_error(c, if n == EPROTO { "the server sent too many descriptors" }
                         else { "the server closed the connection" });
            return false;
        }
        if n < 65536 { return true; }
    }
}

// Takes the next complete message out of what `receive` read. The caller
// owns its descriptors and gives them back with `close_fds`.
fn next_message(c: Connection&, m: Message&) -> bool {
    m.body.clear();
    m.fds.clear();
    if c.incoming.len < 16 { return false; }
    let size = (get_u32(c.incoming, 4) & 0xffffff) as i64;
    let count = get_u32(c.incoming, 12) as i64;
    if c.incoming.len < 16 + size { return false; }
    m.id = get_u32(c.incoming, 0);
    m.op = get_u32(c.incoming, 4) >> 24;
    if count > m.fds.cap || count > c.fds.len {
        set_error(c, "a message is missing descriptors");
        return false;
    }
    m.fds.append(c.fds[..count]);
    drop_front(c.fds, count);
    m.body.append(c.incoming[16..16 + size]);
    drop_front(c.incoming, 16 + size);
    read_footer(c, m.body);
    return true;
}
fn drop_front<T>(xs: T[>..<]&, n: i64) {
    let left = xs.len - n;
    xs[..left].move_from(xs[n..]);
    xs.pop_n(n);
}

// Descriptors that a handler keeps are replaced by -1 in the message.
fn take_fd(m: Message&, index: i64) -> i32 {
    if index < 0 || index >= m.fds.len { return -1; }
    let fd = m.fds[index];
    m.fds[index] = -1;
    return fd;
}
fn close_fds(m: Message&) {
    for fd in m.fds { sys_close(fd); }
    m.fds.clear();
}

// The server numbers its registry changes in a struct after the message. A
// client repeats the last number, which shows which objects it knows about.
fn read_footer(c: Connection&, body: const u8[:]) {
    var r = Reader { data: body };
    let _ = next_value(r);
    if !r.ok || r.at >= body.len { return; }
    var footer = read_struct(r);
    while footer.ok && footer.at < footer.data.len {
        let op = read_id(footer);
        var content = read_struct(footer);
        if footer.ok && op == 0 {
            let generation = read_long(content);
            if content.ok { c.generation = generation; }
        }
    }
}

// Handles what concerns the whole connection. Returns false for messages to
// other objects and for core events that callers may want to look at.
fn handle_core(c: Connection&, m: Message&) -> bool {
    if m.id != CORE { return false; }
    var r = open_message(m.body);
    match m.op {
        ON_DONE => {
            let _ = read_int(r);
            let sequence = read_int(r);
            if r.ok { c.done = max(c.done, sequence); }
            return true;
        },
        ON_PING => {
            let id = read_int(r);
            let sequence = read_int(r);
            if r.ok { send_core(c, CORE_PONG, id, sequence); }
            return true;
        },
        ON_ADD_MEM => {
            let id = read_int(r);
            let _ = read_id(r);
            let fd = take_fd(m, read_fd(r));
            if r.ok && fd >= 0 { c.memory.push(Memory { id: id, fd: fd }); }
            else { sys_close(fd); }
            return true;
        },
        ON_REMOVE_MEM => {
            let id = read_int(r);
            var i: i64 = 0;
            while i < c.memory.len {
                if r.ok && c.memory[i].id == id {
                    sys_close(c.memory[i].fd);
                    c.memory.swap_remove(i);
                } else { i += 1; }
            }
            return true;
        },
        _ => { return false; }
    }
}

fn send_core(c: Connection&, op: i64, a: i64, b: i64) {
    var body: u8[>..] = [];
    let mark = begin_struct(body);
    write_int(body, a);
    write_int(body, b);
    end(body, mark);
    send_message(c, CORE, op, body);
}

// Asks the server to answer once it has handled everything sent so far.
// `c.done` reaches the returned number when it has.
fn sync(c: Connection&) -> i64 {
    let sequence = c.sequence;
    send_core(c, CORE_SYNC, 0, sequence);
    return sequence;
}

// Maps part of the memory that the server announced under `id`.
fn map_memory(c: const Connection&, id: i64, offset: i64, size: i64, writable: bool) -> Map, bool {
    for m in c.memory {
        if m.id == id {
            let map, ok = sys_map(m.fd, offset, size, writable);
            return map, ok;
        }
    }
    return Map {}, false;
}
