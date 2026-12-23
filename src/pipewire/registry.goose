// What the server offers: the nodes that can be captured.
namespace pipewire;

import std;
import os;
import pipewire.sys;
import pipewire.pod;
import pipewire.connection;

struct Node {
    id: i64 = 0,
    serial: i64 = -1,            // unlike the id, never used again
    name: u8[..128] = [],        // usable as a capture target
    description: u8[..128] = [],
    class: u8[..64] = [],        // such as "Audio/Sink" or "Video/Source"
}

fn clip<N>(to: N&, s: const u8[:]) { to = s[..min(s.len, to.cap)]; }

// Appends the server's nodes. False if the connection failed or the server
// did not answer in time.
fn list_nodes(c: Connection&, out: Node[>..]&, timeout_ms: i64) -> bool {
    let registry = new_id(c);
    send_core(c, CORE_GET_REGISTRY, 3, registry);
    let last = sync(c);
    if !flush(c) { return false; }
    let deadline = clock_ns() + timeout_ms * 1000000;
    var m = Message {};
    while c.done < last {
        let left = (deadline - clock_ns()) / 1000000;
        if left <= 0 { set_error(c, "the server did not answer in time"); return false; }
        let fds: i32[1] = [c.fd];
        if sys_wait(fds, left) <= 0 { continue; }
        if !receive(c) { return false; }
        while next_message(c, m) {
            if m.id == registry && m.op == 0 { add_node(m.body, out); }
            else { let _ = handle_core(c, m); }
            close_fds(m);
        }
        if !flush(c) { return false; }
    }
    send_destroy(c, registry);
    return flush(c);
}

fn send_destroy(c: Connection&, id: i64) {
    var b: u8[>..] = [];
    let mark = begin_struct(b);
    write_int(b, id);
    end(b, mark);
    send_message(c, CORE, CORE_DESTROY, b);
}

fn add_node(body: const u8[:], out: Node[>..]&) {
    var r = open_message(body);
    var node = Node { id: read_int(r) };
    let _ = read_int(r);
    let tag = read_string(r);
    let _ = read_int(r);
    var props = read_struct(r);
    let count = read_int(props);
    if !r.ok || !props.ok || tag != "PipeWire:Interface:Node" { return; }
    for i in count {
        let key = read_string(props);
        let value = read_string(props);
        if !props.ok { return; }
        if key == "node.name" { clip(node.name, value); }
        else if key == "node.description" { clip(node.description, value); }
        else if key == "media.class" { clip(node.class, value); }
        else if key == "object.serial" {
            let serial, ok = parse_int(value);
            if ok { node.serial = serial; }
        }
    }
    out.push(node);
}
