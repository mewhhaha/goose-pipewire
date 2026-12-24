// Every call to the operating system. The rest of the library sees file
// descriptors, results that are negative errno values on failure, and
// native addresses of shared memory. The functions come from the Linux host
// of goose-to-wasm, which `wtime-aot --host` links in. See build.sh.
namespace pipewire;

import std;

extern fn linux_read(out: u8[:], fd: i64) -> i64;
extern fn linux_write(data: const u8[:], fd: i64) -> i64;
extern fn linux_close(fd: i64) -> i64;
extern fn linux_getpid() -> i64;
extern fn linux_getuid() -> i64;
extern fn linux_environment() -> i64;
extern fn linux_size(fd: i64) -> i64;
extern fn linux_fcntl(fd: i64, op: i64, arg: i64) -> i64;
extern fn linux_poll_us(records: i32[:], timeout_us: i64) -> i64;
extern fn linux_connect_unix(path: const u8[:], flags: i64) -> i64;
extern fn linux_send(data: const u8[:], fds: const i32[:], fd: i64, flags: i64) -> i64;
extern fn linux_receive(out: u8[:], fds: i32[:], fd: i64, flags: i64) -> i64;
extern fn linux_map(fd: i64, offset: i64, len: i64, writable: i64) -> i64;
extern fn linux_unmap(at: i64, len: i64) -> i64;
extern fn linux_copy_in(out: u8[:], at: i64) -> i64;
extern fn linux_copy_in32(out: f32[:], at: i64) -> i64;
extern fn linux_load32(at: i64) -> i64;
extern fn linux_load64(at: i64) -> i64;
extern fn linux_store32(at: i64, value: i64) -> i64;
extern fn linux_store64(at: i64, value: i64) -> i64;
extern fn linux_add32(at: i64, value: i64) -> i64;
extern fn linux_cas32(at: i64, expected: i64, value: i64) -> i64;

const PAGE: i64 = 65536;   // the largest page size on arm64
const MAX_FDS: i64 = 28;   // the most descriptors PipeWire puts in one sendmsg
const EINTR: i64 = -4;
const EAGAIN: i64 = -11;
const EPROTO: i64 = -71;

// Connects to a Unix stream socket. A path that starts with a zero byte is a
// name in the abstract namespace. The descriptor does not block.
fn sys_connect(path: const u8[:]) -> i64 { linux_connect_unix(path, 0x800) }   // NONBLOCK
fn sys_send(fd: i32, data: const u8[:]) -> i64 {
    if data.len == 0 { return 0; }
    return linux_send(data, [], fd, 0x40);   // DONTWAIT
}

// Receives bytes and any descriptors that came with them. Zero is the end.
fn sys_receive(fd: i32, data: u8[:], fds: i32[>..<]&) -> i64 {
    var got: i32[MAX_FDS] = [0; MAX_FDS];
    let n = linux_receive(data, got[..], fd, 0x40);
    // EMSGSIZE: some descriptors are lost, so messages no longer add up.
    if n == -90 { return EPROTO; }
    if n < 0 { return n; }
    // The upper half counts the descriptors.
    for i in n >> 32 { fds.push(got[i]); }
    return n & 0xffffffff;
}

// Waits until one of the descriptors can be read or has failed. Bit i of the
// result stands for fds[i]. Negative descriptors are ignored.
fn sys_wait(fds: const i32[:], ms: i64) -> i64 {
    var records: i32[16] = [0; 16];
    assert(fds.len <= 8);
    for fd, i in fds {
        records[2 * i] = fd;
        records[2 * i + 1] = 1;
    }
    let n = linux_poll_us(records[..2 * fds.len], ms * 1000);
    if n < 0 { return n; }
    var ready: i64 = 0;
    for i in fds.len { if (records[2 * i + 1] >> 16) != 0 { ready |= 1 << i; } }
    return ready;
}

fn wait_writable(fd: i32) -> bool {
    var record: i32[2] = [fd, 4];
    return linux_poll_us(record[..], 5000 * 1000) > 0;
}

fn sys_close(fd: i32) { if fd >= 0 { let _ = linux_close(fd); } }
fn sys_set_nonblocking(fd: i32) { let _ = linux_fcntl(fd, 4, linux_fcntl(fd, 3, 0) | 0x800); }
fn sys_pid() -> i64 { linux_getpid() }
fn sys_uid() -> i64 { linux_getuid() }
fn sys_size(fd: i32) -> i64 { linux_size(fd) }

// Reads an environment variable. False if it is not set or empty. The `os`
// module would only see it if the user started the program with --allow-env.
fn sys_env(name: const u8[:], out: u8[>..]&) -> bool {
    let fd = linux_environment();
    if fd < 0 { return false; }
    var all: u8[>..] = [];
    loop {
        var part: u8[4096] = [0; 4096];
        let n = linux_read(part[..], fd);
        if n == EINTR { continue; }
        if n <= 0 { break; }
        all.append(part[..n]);
    }
    let _ = linux_close(fd);
    var start: i64 = 0;
    for b, i in all {
        if b != 0 { continue; }
        let entry = all[start..i];
        if entry.len > name.len && entry[name.len] == '=' && entry[..name.len] == name {
            out.append(entry[name.len + 1..]);
            return entry.len > name.len + 1;
        }
        start = i + 1;
    }
    return false;
}

// Reads an eventfd's count and clears it. Zero means nobody signalled.
fn sys_take_event(fd: i32) -> u64 {
    var n: u8[8] = [0; 8];
    if linux_read(n[..], fd) != 8 { return 0; }
    return get_u32(n, 0) as u64 | get_u32(n, 4) as u64 << 32;
}
fn sys_signal_event(fd: i32) { let one: u8[8] = [1, 0, 0, 0, 0, 0, 0, 0]; let _ = linux_write(one[..], fd); }

// A shared mapping. `at` is the address of the requested offset, which need
// not start a page.
struct Map { at: u64 = 0, base: u64 = 0, size: i64 = 0 }

fn sys_map(fd: i32, offset: i64, size: i64, writable: bool) -> Map, bool {
    if fd < 0 || offset < 0 || size <= 0 { return Map {}, false; }
    // Touching pages past the end of the file would kill the process.
    let have = sys_size(fd);
    if have < 0 || size > have || offset > have - size { return Map {}, false; }
    let start = offset & ~(PAGE - 1);
    let length = size + offset - start;
    let base = linux_map(fd, start, length, if writable { 1 } else { 0 });
    if base < 0 { return Map {}, false; }
    return Map { at: (base + offset - start) as! u64, base: base as! u64, size: length }, true;
}
fn sys_unmap(m: Map&) {
    if m.base != 0 { let _ = linux_unmap(m.base as! i64, m.size); }
    m = Map {};
}

// Shared memory. The caller has checked that the range is mapped.
inline fn load32(at: u64) -> u32 { linux_load32(at as! i64) as! u32 }
inline fn store32(at: u64, v: u32) { let _ = linux_store32(at as! i64, v); }
inline fn load64(at: u64) -> u64 { linux_load64(at as! i64) as! u64 }
inline fn store64(at: u64, v: u64) { let _ = linux_store64(at as! i64, v as! i64); }
inline fn add32(at: u64, v: u32) -> u32 { (linux_add32(at as! i64, v) + v) as! u32 }
inline fn subtract32(at: u64, v: u32) -> u32 { (linux_add32(at as! i64, -(v as i64)) - v) as! u32 }
inline fn swap32(at: u64, old: u32, new: u32) -> bool { linux_cas32(at as! i64, old, new) == old }
fn load_bytes(to: u8[:], at: u64) { let _ = linux_copy_in(to, at as! i64); }
fn load_floats(to: f32[:], at: u64) { let _ = linux_copy_in32(to, at as! i64); }
