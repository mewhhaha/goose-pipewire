// Every call to the operating system. The rest of the library sees file
// descriptors, results that are negative errno values on failure, and
// native addresses of shared memory. Native builds bind libc. This is the
// only file to change for Goose programs that reach Linux another way.
namespace pipewire;

import std;

extern "libc.so.6" {
    fn c_errno() -> u64 = "__errno_location";
    fn c_socket(domain: i32, kind: i32, protocol: i32) -> i32 = "socket";
    fn c_connect(fd: i32, address: const u8&, len: u32) -> i32 = "connect";
    fn c_send(fd: i32, data: const u8&, n: u64, flags: i32) -> i64 = "send";
    fn c_recvmsg(fd: i32, header: u64&, flags: i32) -> i64 = "recvmsg";
    fn c_poll(fds: i32&, n: u64, ms: i32) -> i32 = "poll";
    fn c_read(fd: i32, value: u64&, n: u64) -> i64 = "read";
    fn c_write(fd: i32, value: const u64&, n: u64) -> i64 = "write";
    fn c_close(fd: i32) -> i32 = "close";
    fn c_getpid() -> i32 = "getpid";
    fn c_fcntl(fd: i32, command: i32, flags: i32) -> i32 = "fcntl";
    fn c_getuid() -> u32 = "getuid";
    fn c_lseek(fd: i32, at: i64, whence: i32) -> i64 = "lseek";
    fn c_mmap(at: u64, n: u64, protection: i32, flags: i32, fd: i32, offset: i64) -> u64 = "mmap";
    fn c_munmap(at: u64, n: u64) -> i32 = "munmap";
    fn c_load_bytes(to: u8&, from: u64, n: u64) -> u64 = "memcpy";
    fn c_load_i32(to: i32&, from: u64, n: u64) -> u64 = "memcpy";
    fn c_load_f32(to: f32&, from: u64, n: u64) -> u64 = "memcpy";
    // Moving nothing returns the destination, which is the array's address.
    fn c_address(to: u8&, from: const u8&, n: u64) -> u64 = "memmove";
}
extern "libatomic.so.1" {
    fn c_load32(at: u64, order: i32) -> u32 = "__atomic_load_4";
    fn c_store32(at: u64, value: u32, order: i32) = "__atomic_store_4";
    fn c_load64(at: u64, order: i32) -> u64 = "__atomic_load_8";
    fn c_store64(at: u64, value: u64, order: i32) = "__atomic_store_8";
    fn c_sub32(at: u64, value: u32, order: i32) -> u32 = "__atomic_sub_fetch_4";
    fn c_add32(at: u64, value: u32, order: i32) -> u32 = "__atomic_add_fetch_4";
    fn c_swap32(at: u64, old: u32&, new: u32, success: i32, failure: i32) -> bool = "__atomic_compare_exchange_4";
}

const SEQ_CST: i32 = 5;
const PAGE: i64 = 4096;
const MAX_FDS: i64 = 28;   // the most descriptors PipeWire puts in one sendmsg
const EINTR: i64 = -4;
const EAGAIN: i64 = -11;
const EPROTO: i64 = -71;

fn failure() -> i64 {
    var e: i32 = 0;
    let _ = c_load_i32(e, c_errno(), 4);
    return -(e as i64);
}
fn result(r: i64) -> i64 { if r < 0 { failure() } else { r } }

// Connects to a Unix stream socket. A path that starts with a zero byte is a
// name in the abstract namespace. The descriptor does not block.
fn sys_connect(path: const u8[:]) -> i64 {
    var address: u8[110] = [0; 110];
    if path.len == 0 || path.len > 107 { return -36; }
    address[0] = 1;
    for b, i in path { address[2 + i] = b; }
    // SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK
    let fd = c_socket(1, 1 | 0x80000 | 0x800, 0);
    if fd < 0 { return failure(); }
    if c_connect(fd, address[0], (path.len + (if path[0] == 0 { 2 } else { 3 })) as u32) < 0 {
        let e = failure();
        sys_close(fd);
        return e;
    }
    return fd;
}

fn sys_send(fd: i32, data: const u8[:]) -> i64 {
    if data.len == 0 { return 0; }
    return result(c_send(fd, data[0], data.len as u64, 0x4000 | 0x40));   // NOSIGNAL, DONTWAIT
}

// Receives bytes and any descriptors that came with them. Zero is the end.
fn sys_receive(fd: i32, data: u8[:], fds: i32[>..<]&) -> i64 {
    var control: u8[128] = [0; 128];
    var vector: u64[2] = [c_address(data[0], data[0], 0), data.len as u64];
    var header: u64[7] = [0; 7];
    let vector_at = address_of(vector);
    header[2] = vector_at;
    header[3] = 1;
    header[4] = c_address(control[0], control[0], 0);
    header[5] = 128;
    let n = result(c_recvmsg(fd, header[0], 0x40000000 | 0x40));   // CMSG_CLOEXEC, DONTWAIT
    if n < 0 { return n; }
    var at: i64 = 0;
    let end = header[5] as i64;
    while at + 16 <= end {
        let size = get_u32(control, at) as i64;
        if size < 16 || at + size > end { break; }
        // SOL_SOCKET, SCM_RIGHTS
        if get_u32(control, at + 8) == 1 && get_u32(control, at + 12) == 1 {
            var i = at + 16;
            while i + 4 <= at + size {
                fds.push(get_u32(control, i) as! i32);
                i += 4;
            }
        }
        at += (size + 7) & ~7;
    }
    // MSG_CTRUNC: some descriptors are lost, so messages no longer add up.
    if header[6] & 8 != 0 { return EPROTO; }
    return n;
}

fn address_of(words: u64[:]) -> u64 { c_address_words(words[0], words[0], 0) }
extern "libc.so.6" {
    fn c_address_words(to: u64&, from: const u64&, n: u64) -> u64 = "memmove";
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
    let n = result(c_poll(records[0], fds.len as u64, clamp(ms, -1, 2147483647) as i32));
    if n < 0 { return n; }
    var ready: i64 = 0;
    for i in fds.len { if (records[2 * i + 1] >> 16) != 0 { ready |= 1 << i; } }
    return ready;
}

fn wait_writable(fd: i32) -> bool {
    var record: i32[2] = [fd, 4];
    return c_poll(record[0], 1, 5000) > 0;
}

fn sys_close(fd: i32) { if fd >= 0 { let _ = c_close(fd); } }
fn sys_set_nonblocking(fd: i32) { let _ = c_fcntl(fd, 4, c_fcntl(fd, 3, 0) | 0x800); }
fn sys_pid() -> i64 { c_getpid() }
fn sys_uid() -> i64 { c_getuid() }
fn sys_size(fd: i32) -> i64 { result(c_lseek(fd, 0, 2)) }

// Reads an eventfd's count and clears it. Zero means nobody signalled.
fn sys_take_event(fd: i32) -> u64 {
    var n: u64 = 0;
    if c_read(fd, n, 8) != 8 { return 0; }
    return n;
}
fn sys_signal_event(fd: i32) { let one: u64 = 1; let _ = c_write(fd, one, 8); }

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
    let base = c_mmap(0, length as u64, if writable { 3 } else { 1 }, 1, fd, start);
    if base == 0xffffffffffffffff { return Map {}, false; }
    return Map { at: base + (offset - start) as u64, base: base, size: length }, true;
}
fn sys_unmap(m: Map&) {
    if m.base != 0 { let _ = c_munmap(m.base, m.size as u64); }
    m = Map {};
}

// Shared memory. The caller has checked that the range is mapped.
inline fn load32(at: u64) -> u32 { c_load32(at, SEQ_CST) }
inline fn store32(at: u64, v: u32) { c_store32(at, v, SEQ_CST); }
inline fn load64(at: u64) -> u64 { c_load64(at, SEQ_CST) }
inline fn store64(at: u64, v: u64) { c_store64(at, v, SEQ_CST); }
inline fn add32(at: u64, v: u32) -> u32 { c_add32(at, v, SEQ_CST) }
inline fn subtract32(at: u64, v: u32) -> u32 { c_sub32(at, v, SEQ_CST) }
inline fn swap32(at: u64, old: u32, new: u32) -> bool {
    var expected = old;
    return c_swap32(at, expected, new, SEQ_CST, SEQ_CST);
}
fn load_bytes(to: u8[:], at: u64) {
    if to.len > 0 { let _ = c_load_bytes(to[0], at, to.len as u64); }
}
fn load_floats(to: f32[:], at: u64) {
    if to.len > 0 { let _ = c_load_f32(to[0], at, to.len as u64 * 4); }
}
