// Asking for a screen the way sandboxed and Wayland programs must: the
// desktop shows its own dialog, the user picks what to share, and we get a
// PipeWire connection on which only that is visible.
//
// Not needed for sound, or where a program may talk to PipeWire itself.
namespace pipewire;

import std;
import os;
import pipewire.sys;
import pipewire.pod;
import pipewire.connection;
import pipewire.registry;
import pipewire.dbus;

const PORTAL: const u8[:] = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: const u8[:] = "/org/freedesktop/portal/desktop";
const SCREEN_CAST: const u8[:] = "org.freedesktop.portal.ScreenCast";

// What the user may pick from. Add them up to allow several.
const MONITOR: i64 = 1;
const WINDOW: i64 = 2;

struct ShareRequest {
    kinds: i64 = 3,                // MONITOR + WINDOW
    several: bool = false,         // let the user pick more than one
    cursor: bool = true,           // draw the pointer into the picture
    remember: bool = false,        // ask for a token that skips the dialog next time
    token: const u8[:] = "",       // the token from an earlier time
    window: const u8[:] = "",      // the window that the dialog belongs to
}

struct Shared {
    node: i64 = 0,
    serial: i64 = -1,              // the target to capture
    kind: i64 = 0,                 // MONITOR or WINDOW, 0 if not told
    x: i64 = 0,                    // where a monitor is on the desktop
    y: i64 = 0,
    width: i64 = 0,                // in the desktop's units, not pixels
    height: i64 = 0,
}

enum Answer { Shared, Declined, Failed }

struct Portal {
    session: u8[..256] = [],
    owner: u8[..64] = [],          // the portal's own name on the bus
    requests: i64 = 0,
    token: u8[..256] = [],         // for ShareRequest.token next time, or empty
    shared: Shared[>..] = [],
}

// Shows the dialog and waits for the user's choice, which `p.shared` then
// holds. The reason for a failure is in `b.error`. Keep the bus open while
// capturing, because the desktop ends the share when it closes.
fn share_screen(b: Bus&, p: Portal&, request: ShareRequest, timeout_ms: i64) -> Answer {
    let deadline = clock_ns() + timeout_ms * 1000000;
    if b.fd < 0 && !bus_connect(b, min(timeout_ms, 10000)) { return Answer.Failed; }
    var results: u8[>..] = [];
    var body: u8[>..] = [];
    bus_string(body, "type='signal',interface='org.freedesktop.portal.Request',member='Response'");
    let _ = bus_call(b, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", "s", body);
    body.clear();
    var token = next_token(p);
    var mark = bus_begin_dictionary(body);
    text_option(body, "handle_token", token);
    text_option(body, "session_handle_token", token);
    bus_end_dictionary(body, mark);
    var answer = portal_request(b, p, "CreateSession", "a{sv}", body, token, results, deadline);
    if answer != Answer.Shared { return answer; }
    read_results(p, results);
    if p.session.len == 0 { bus_error(b, "the desktop portal opened no session"); return Answer.Failed; }

    body.clear();
    token = next_token(p);
    bus_string(body, p.session);
    mark = bus_begin_dictionary(body);
    text_option(body, "handle_token", token);
    number_option(body, "types", request.kinds);
    bus_entry(body, "multiple", "b");
    bus_u32(body, if request.several { 1 } else { 0 });
    number_option(body, "cursor_mode", if request.cursor { 2 } else { 1 });
    if request.remember { number_option(body, "persist_mode", 2); }
    if request.token.len > 0 { text_option(body, "restore_token", request.token); }
    bus_end_dictionary(body, mark);
    answer = portal_request(b, p, "SelectSources", "oa{sv}", body, token, results, deadline);
    if answer != Answer.Shared { return answer; }

    body.clear();
    token = next_token(p);
    bus_string(body, p.session);
    bus_string(body, request.window);
    mark = bus_begin_dictionary(body);
    text_option(body, "handle_token", token);
    bus_end_dictionary(body, mark);
    answer = portal_request(b, p, "Start", "osa{sv}", body, token, results, deadline);
    if answer != Answer.Shared { return answer; }
    p.shared.clear();
    p.token.clear();
    read_results(p, results);
    if p.shared.len == 0 { bus_error(b, "the desktop portal shared nothing"); return Answer.Failed; }
    return Answer.Shared;
}

// Opens the PipeWire connection on which the shared screens can be captured.
// Each holds one stream, so call this once for every screen.
fn share_connect(b: Bus&, p: Portal&, c: Connection&, application: const u8[:]) -> bool {
    let deadline = clock_ns() + 10000000000;
    var body: u8[>..] = [];
    bus_string(body, p.session);
    let mark = bus_begin_dictionary(body);
    bus_end_dictionary(body, mark);
    let serial = bus_call(b, PORTAL, PORTAL_PATH, SCREEN_CAST, "OpenPipeWireRemote", "oa{sv}", body);
    var m = BusMessage {};
    while serial != 0 && bus_next(b, m, deadline) {
        if m.reply_to != serial { close_all(m); continue; }
        if m.kind == REPLY && m.signature[..] == "h" && m.fds.len == 1 {
            // The connection owns the descriptor from here on.
            sys_set_nonblocking(m.fds[0]);
            if !connect_fd(c, m.fds[0], application) { return false; }
            return find_serials(p, c);
        }
        close_all(m);
        break;
    }
    set_error(c, "the desktop portal gave no PipeWire connection");
    return false;
}

// Session managers find a target by its serial, but the portal tells the id.
fn find_serials(p: Portal&, c: Connection&) -> bool {
    var nodes: Node[>..] = [];
    if !list_nodes(c, nodes, 5000) { return false; }
    for &s in p.shared {
        for &n in nodes { if n.id == s.node { s.serial = n.serial; } }
        if s.serial < 0 { set_error(c, "the shared screen is already gone"); return false; }
    }
    return true;
}

// Ends the share, also on the desktop's side.
fn share_end(b: Bus&, p: Portal&) {
    if p.session.len > 0 {
        let _ = bus_call(b, PORTAL, p.session, "org.freedesktop.portal.Session", "Close", "", "");
    }
    p.session.clear();
    p.shared.clear();
    bus_close(b);
}

fn next_token(p: Portal&) -> u8[..32] {
    p.requests += 1;
    var text: u8[>..] = [];
    format(text, "goose", sys_pid(), "_", p.requests);
    var out: u8[..32] = [];
    out.append(text);
    return out;
}
fn text_option(b: u8[>..]&, key: const u8[:], value: const u8[:]) {
    bus_entry(b, key, "s");
    bus_string(b, value);
}
fn number_option(b: u8[>..]&, key: const u8[:], value: i64) {
    bus_entry(b, key, "u");
    bus_u32(b, value as! u32);
}

// Portal methods answer twice. The reply only names a request object, and
// the outcome comes as a signal from that object once the user has decided.
fn portal_request(b: Bus&, p: Portal&, member: const u8[:], signature: const u8[:], body: const u8[:], token: const u8[:],
                  results: u8[>..]&, deadline: i64) -> Answer {
    var path: u8[>..] = [];
    path.append(PORTAL_PATH);
    path.append("/request/");
    for ch in b.name[1..] { path.push(if ch == '.' { '_' } else { ch }); }
    path.push('/');
    path.append(token);
    let serial = bus_call(b, PORTAL, PORTAL_PATH, SCREEN_CAST, member, signature, body);
    if serial == 0 { return Answer.Failed; }
    var m = BusMessage {};
    while bus_next(b, m, deadline) {
        close_all(m);
        if m.reply_to == serial && m.kind == FAILURE {
            var why: u8[>..] = [];
            var r = BusReader { data: m.body };
            let text = if m.signature.len > 0 && m.signature[0] == 's' { read_text(r) } else { "" };
            format(why, "the desktop portal refused ", member, ": ", if text.len > 0 { text } else { m.problem[..] });
            bus_error(b, why);
            return Answer.Failed;
        }
        if m.reply_to == serial && m.kind == REPLY {
            clip(p.owner, m.sender);
            // Old portals pick a path of their own.
            var r = BusReader { data: m.body };
            let actual = read_text(r);
            if r.ok && m.signature[..] == "o" { path.clear(); path.append(actual); }
        }
        // Others on the bus can send signals too, so look who it is.
        if m.kind == SIGNAL && m.member[..] == "Response" && m.path[..] == path[..]
            && m.signature[..] == "ua{sv}" && p.owner.len > 0 && m.sender[..] == p.owner[..] {
            var r = BusReader { data: m.body };
            let code = read_u32(r);
            results.clear();
            results.append(m.body);
            if r.ok && code == 0 { return Answer.Shared; }
            if r.ok && code == 1 { return Answer.Declined; }
            bus_error(b, "the desktop portal ended the request");
            return Answer.Failed;
        }
    }
    bus_error(b, "nobody answered the desktop's question in time");
    return Answer.Failed;
}

fn read_results(p: Portal&, body: const u8[:]) {
    var r = BusReader { data: body };
    let _ = read_u32(r);
    let end = read_array(r, 8);
    while r.ok && r.at < end {
        bus_align(r, 8);
        let key = read_text(r);
        let signature = read_signature(r);
        if key == "session_handle" && (signature == "s" || signature == "o") {
            clip(p.session, read_text(r));
        } else if key == "restore_token" && signature == "s" {
            clip(p.token, read_text(r));
        } else if key == "streams" && signature == "a(ua{sv})" { read_streams(p, r); }
        else { let _ = skip_value(r, signature, 0, 0); }
    }
}
fn read_streams(p: Portal&, r: BusReader&) {
    let end = read_array(r, 8);
    while r.ok && r.at < end {
        bus_align(r, 8);
        var s = Shared { node: read_u32(r) };
        let last = read_array(r, 8);
        while r.ok && r.at < last {
            bus_align(r, 8);
            let key = read_text(r);
            let signature = read_signature(r);
            if signature == "(ii)" && (key == "position" || key == "size") {
                bus_align(r, 8);
                let a = read_u32(r) as! i32 as i64;
                let b = read_u32(r) as! i32 as i64;
                if key == "size" { s.width = a; s.height = b; } else { s.x = a; s.y = b; }
            } else if signature == "u" && key == "source_type" { s.kind = read_u32(r); }
            else { let _ = skip_value(r, signature, 0, 0); }
        }
        if r.ok { p.shared.push(s); }
    }
}
