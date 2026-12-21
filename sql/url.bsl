//*
连接串的公共部分（各驱动的 url.bsl 只管自己的 scheme 和参数）：

- `parse_count(s)`：参数里的条数（statement_cache=64 这种），只认十进制、不超过 9 位；
- `dial(C, a, io, host, port, opts)`：查主机的地址（DNS、hosts），按系统给的顺序一个个试 `C.connect(a, io, addr, opts)`，第一个连上的就是；
  都连不上时给最后一个错误。
*//

import std.core.mem;
import std.io;

pub fn parse_count(s: []const u8) !u32 {
    if (s.len == 0 or s.len > 9) return error.bad_parameter;
    var n: u32 = 0;
    for ch in s {
        if (ch < '0' or ch > '9') return error.bad_parameter;
        n = n * 10 + (ch - '0') as u32;
    }
    return n;
}

pub fn dial(C: type, a: mem.Allocator, stream_io: io.Io, host: []const u8, port: u16, opts: $O) !C {
    const addrs = try io.lookup(stream_io, a, host, port);
    defer mem.free(a, addrs);
    var last: anyerror = error.address_not_available;
    for addr in addrs {
        return C.connect(a, stream_io, addr, opts) catch |e| {
            last = e;
            continue;
        };
    }
    return last;
}

test "parse_count：十进制、空的和非数字报错" {
    try #expect(try parse_count("64") == 64 and try parse_count("0") == 0);
    try #expect(fails(""));
    try #expect(fails("x1"));
    try #expect(fails("1234567890"));
}

fn fails(s: []const u8) bool {
    _ = parse_count(s) catch return true;
    return false;
}
