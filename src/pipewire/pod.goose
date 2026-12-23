// SPA PODs, the typed values that PipeWire messages are made of. Each is an
// 8-byte header (body size, type), then the body, padded to 8 bytes.
namespace pipewire;

import std;

const POD_NONE: u32 = 1;
const POD_BOOL: u32 = 2;
const POD_ID: u32 = 3;
const POD_INT: u32 = 4;
const POD_LONG: u32 = 5;
const POD_FLOAT: u32 = 6;
const POD_STRING: u32 = 8;
const POD_RECTANGLE: u32 = 10;
const POD_FRACTION: u32 = 11;
const POD_ARRAY: u32 = 13;
const POD_STRUCT: u32 = 14;
const POD_OBJECT: u32 = 15;
const POD_FD: u32 = 18;
const POD_CHOICE: u32 = 19;

const CHOICE_RANGE: u32 = 1;   // default, min, max
const CHOICE_ENUM: u32 = 3;    // default, then every alternative
const CHOICE_FLAGS: u32 = 4;

fn get_u32(b: const u8[:], at: i64) -> u32 {
    let s = b[at..at + 4];
    return s[0] | ((s[1] as u32) << 8) | ((s[2] as u32) << 16) | ((s[3] as u32) << 24);
}
fn get_u64(b: const u8[:], at: i64) -> u64 {
    return (get_u32(b, at) as u64) | ((get_u32(b, at + 4) as u64) << 32);
}
fn put_u32(b: u8[>..]&, v: u32) { for i in 4 { b.push((v >> (8 * i)) as! u8); } }
fn put_u64(b: u8[>..]&, v: u64) { for i in 8 { b.push((v >> (8 * i)) as! u8); } }
fn set_u32(b: u8[:], at: i64, v: u32) { for i in 4 { b[at + i] = (v >> (8 * i)) as! u8; } }

// Writing. Values go one after the other. `begin` functions return a mark
// that `end` needs to fill in the size.
fn write_word(b: u8[>..]&, tag: u32, v: u32) {
    put_u32(b, 4);
    put_u32(b, tag);
    put_u32(b, v);
    put_u32(b, 0);
}
fn write_none(b: u8[>..]&) { put_u32(b, 0); put_u32(b, POD_NONE); }
fn write_bool(b: u8[>..]&, v: bool) { write_word(b, POD_BOOL, if v { 1 } else { 0 }); }
fn write_id(b: u8[>..]&, v: u32) { write_word(b, POD_ID, v); }
fn write_int(b: u8[>..]&, v: i64) { write_word(b, POD_INT, v as! u32); }
fn write_long(b: u8[>..]&, v: i64) { put_u32(b, 8); put_u32(b, POD_LONG); put_u64(b, v as! u64); }
fn write_string(b: u8[>..]&, s: const u8[:]) {
    put_u32(b, (s.len + 1) as u32);
    put_u32(b, POD_STRING);
    b.append(s);
    b.push(0);
    while b.len % 8 != 0 { b.push(0); }
}
fn write_pair(b: u8[>..]&, tag: u32, x: u32, y: u32) {
    put_u32(b, 8);
    put_u32(b, tag);
    put_u32(b, x);
    put_u32(b, y);
}
fn begin_struct(b: u8[>..]&) -> i64 {
    put_u32(b, 0);
    put_u32(b, POD_STRUCT);
    return b.len;
}
fn begin_object(b: u8[>..]&, tag: u32, id: u32) -> i64 {
    put_u32(b, 0);
    put_u32(b, POD_OBJECT);
    let mark = b.len;
    put_u32(b, tag);
    put_u32(b, id);
    return mark;
}
fn write_key(b: u8[>..]&, key: u32) { put_u32(b, key); put_u32(b, 0); }
// The alternatives follow as bare words, `size` bytes for each.
fn begin_choice(b: u8[>..]&, kind: u32, tag: u32, size: u32) -> i64 {
    put_u32(b, 0);
    put_u32(b, POD_CHOICE);
    let mark = b.len;
    put_u32(b, kind);
    put_u32(b, 0);
    put_u32(b, size);
    put_u32(b, tag);
    return mark;
}
fn begin_array(b: u8[>..]&, tag: u32, size: u32) -> i64 {
    put_u32(b, 0);
    put_u32(b, POD_ARRAY);
    let mark = b.len;
    put_u32(b, size);
    put_u32(b, tag);
    return mark;
}
fn end(b: u8[>..]&, mark: i64) {
    set_u32(b, mark - 8, (b.len - mark) as u32);
    while b.len % 8 != 0 { b.push(0); }
}

// Reading. A Reader walks the values in a struct's body. A value that is
// missing or has another type reads as zero and clears `ok`, so callers can
// read a whole message and check once.
struct Reader { data: const u8[:], at: i64 = 0, ok: bool = true }

struct Value { tag: u32, body: const u8[:] }

fn next_value(r: Reader&) -> Value {
    let left = r.data.len - r.at;
    if left >= 8 {
        let size: i64 = get_u32(r.data, r.at);
        let tag = get_u32(r.data, r.at + 4);
        if size <= left - 8 {
            let body = r.data[r.at + 8..r.at + 8 + size];
            r.at = min(r.at + 8 + ((size + 7) & ~7), r.data.len);
            return Value { tag: tag, body: body };
        }
    }
    r.ok = false;
    r.at = r.data.len;
    return Value { tag: 0, body: r.data[..0] };
}
// A choice stands for its default, which comes first.
fn settled(v: Value) -> Value {
    if v.tag != POD_CHOICE || v.body.len < 16 { return v; }
    let size: i64 = get_u32(v.body, 8);
    if size > v.body.len - 16 { return v; }
    return Value { tag: get_u32(v.body, 12), body: v.body[16..16 + size] };
}
fn word_of(v: Value, tag: u32) -> u32, bool {
    let s = settled(v);
    if s.tag != tag || s.body.len < 4 { return 0, false; }
    return get_u32(s.body, 0), true;
}
fn pair_of(v: Value, tag: u32) -> u32, u32, bool {
    let s = settled(v);
    if s.tag != tag || s.body.len < 8 { return 0, 0, false; }
    return get_u32(s.body, 0), get_u32(s.body, 4), true;
}
fn read_word(r: Reader&, tag: u32) -> u32 {
    let v, ok = word_of(next_value(r), tag);
    if !ok { r.ok = false; }
    return v;
}
fn read_int(r: Reader&) -> i64 { read_word(r, POD_INT) as! i32 }
fn read_id(r: Reader&) -> u32 { read_word(r, POD_ID) }
fn read_long(r: Reader&) -> i64 {
    let v = next_value(r);
    if v.tag != POD_LONG || v.body.len < 8 { r.ok = false; return 0; }
    return get_u64(v.body, 0) as! i64;
}
// The index of a descriptor in the message, or -1 for none.
fn read_fd(r: Reader&) -> i64 {
    let v = next_value(r);
    if v.tag != POD_FD || v.body.len < 8 { r.ok = false; return -1; }
    return get_u64(v.body, 0) as! i64;
}
// None reads as an empty string.
fn read_string(r: Reader&) -> const u8[:] {
    let v = next_value(r);
    if v.tag == POD_NONE { return v.body[..0]; }
    if v.tag != POD_STRING || v.body.len == 0 || v.body[v.body.len - 1] != 0 {
        r.ok = false;
        return v.body[..0];
    }
    return v.body[..v.body.len - 1];
}
fn read_struct(r: Reader&) -> Reader {
    let v = next_value(r);
    if v.tag != POD_STRUCT { r.ok = false; return Reader { data: v.body[..0] }; }
    return Reader { data: v.body };
}
fn open_message(body: const u8[:]) -> Reader {
    var outer = Reader { data: body };
    let inner = read_struct(outer);
    return Reader { data: inner.data, ok: outer.ok };
}

// The value of a property in an object, or a Value of type 0.
fn property(object: Value, key: u32) -> Value {
    if object.tag == POD_OBJECT && object.body.len >= 8 {
        var r = Reader { data: object.body, at: 8 };
        while r.ok && r.at + 16 <= r.data.len {
            let k = get_u32(r.data, r.at);
            r.at += 8;
            let v = next_value(r);
            if k == key { return v; }
        }
    }
    return Value { tag: 0, body: object.body[..0] };
}
fn object_type(v: Value) -> u32 {
    if v.tag != POD_OBJECT || v.body.len < 8 { return 0; }
    return get_u32(v.body, 0);
}
fn object_id(v: Value) -> u32 {
    if v.tag != POD_OBJECT || v.body.len < 8 { return 0; }
    return get_u32(v.body, 4);
}
