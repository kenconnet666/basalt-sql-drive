//*
MySQL / MariaDB 客户端协议的编解码（纯字节，不碰网络）：参考 MySQL 内部文档 "MySQL Internals Manual: Client/Server Protocol"，
实现思路对照 mysql_async / mysql_common（MIT / Apache-2.0）、go-sql-driver/mysql（MPL-2.0，只看逻辑、没抄代码）。
包：3 字节小端长度 + 1 字节序号 + 内容（内容满 0xffffff 时后面还有续包）；整数小端；长度编码整数（lenenc）。
*//

import std.core.collections.{List};
import std.core.mem;
import std.core.testing;
import std.crypto.{Sha1, Sha256};

// ---------------------------------------------------------------- 包

pub const Packet = struct { seq: u8, body: []const u8 };

/// 从缓冲里切一个完整的包；不够返回 null，consumed 是用掉的字节数（续包由调用的人拼）
pub fn frame(buf: []const u8, consumed: *usize) ?Packet {
    if (buf.len < 4) return null;
    const n = (buf[0] as usize) | ((buf[1] as usize) << 8) | ((buf[2] as usize) << 16);
    if (buf.len < 4 + n) return null;
    consumed.* = 4 + n;
    return .{ .seq = buf[3], .body = buf[4 .. 4 + n] };
}

pub const Writer = struct {
    buf: List(u8),

    pub fn init(a: mem.Allocator) Writer {
        return .{ .buf = List(u8).init(a) };
    }

    pub fn deinit(self: *Writer) void {
        self.buf.deinit();
    }

    pub fn clear(self: *Writer) void {
        self.buf.items = self.buf.items[0..0];
    }

    pub fn bytes(self: *const Writer) []const u8 {
        return self.buf.items;
    }

    /// 开一个包（长度先占位），返回位置给 end
    pub fn begin(self: *Writer, seq: u8) usize {
        const at = self.buf.items.len;
        self.buf.push(0);
        self.buf.push(0);
        self.buf.push(0);
        self.buf.push(seq);
        return at;
    }

    pub fn end(self: *Writer, at: usize) void {
        const n: u32 = (self.buf.items.len - at - 4) as u32;
        self.buf.items[at] = (n & 0xff) as u8;
        self.buf.items[at + 1] = ((n >> 8) & 0xff) as u8;
        self.buf.items[at + 2] = ((n >> 16) & 0xff) as u8;
    }

    pub fn int1(self: *Writer, v: u8) void {
        self.buf.push(v);
    }

    pub fn int2(self: *Writer, v: u16) void {
        self.buf.push((v & 0xff) as u8);
        self.buf.push(((v >> 8) & 0xff) as u8);
    }

    pub fn int4(self: *Writer, v: u32) void {
        self.buf.push((v & 0xff) as u8);
        self.buf.push(((v >> 8) & 0xff) as u8);
        self.buf.push(((v >> 16) & 0xff) as u8);
        self.buf.push(((v >> 24) & 0xff) as u8);
    }

    pub fn raw(self: *Writer, s: []const u8) void {
        self.buf.append_slice(s);
    }

    pub fn cstr(self: *Writer, s: []const u8) void {
        self.buf.append_slice(s);
        self.buf.push(0);
    }

    pub fn zeros(self: *Writer, n: usize) void {
        var k: usize = 0;
        while (k < n) : (k += 1) { self.buf.push(0); }
    }

    /// 长度编码整数
    pub fn lenenc(self: *Writer, v: u64) void {
        if (v < 251) {
            self.int1(v as u8);
        } else if (v < 65536) {
            self.int1(0xfc);
            self.int2(v as u16);
        } else if (v < 16777216) {
            self.int1(0xfd);
            self.int1((v & 0xff) as u8);
            self.int1(((v >> 8) & 0xff) as u8);
            self.int1(((v >> 16) & 0xff) as u8);
        } else {
            self.int1(0xfe);
            self.int4((v & 0xffff_ffff) as u32);
            self.int4((v >> 32) as u32);
        }
    }

    // ---- 命令（序号都从 0 开始）

    pub fn com_query(self: *Writer, sql: []const u8) void {
        const at = self.begin(0);
        self.int1(0x03);
        self.raw(sql);
        self.end(at);
    }

    pub fn com_quit(self: *Writer) void {
        const at = self.begin(0);
        self.int1(0x01);
        self.end(at);
    }

    pub fn com_ping(self: *Writer) void {
        const at = self.begin(0);
        self.int1(0x0e);
        self.end(at);
    }

    pub fn com_stmt_prepare(self: *Writer, sql: []const u8) void {
        const at = self.begin(0);
        self.int1(0x16);
        self.raw(sql);
        self.end(at);
    }

    pub fn com_stmt_close(self: *Writer, id: u32) void {
        const at = self.begin(0);
        self.int1(0x19);
        self.int4(id);
        self.end(at);
    }
};

pub const Reader = struct {
    b: []const u8,
    at: usize = 0,

    pub fn int1(self: *Reader) !u8 {
        if (self.at + 1 > self.b.len) return error.short_packet;
        const v = self.b[self.at];
        self.at += 1;
        return v;
    }

    pub fn int2(self: *Reader) !u16 {
        if (self.at + 2 > self.b.len) return error.short_packet;
        const v = (self.b[self.at] as u16) | ((self.b[self.at + 1] as u16) << 8);
        self.at += 2;
        return v;
    }

    pub fn int3(self: *Reader) !u32 {
        if (self.at + 3 > self.b.len) return error.short_packet;
        const v = (self.b[self.at] as u32) | ((self.b[self.at + 1] as u32) << 8) | ((self.b[self.at + 2] as u32) << 16);
        self.at += 3;
        return v;
    }

    pub fn int4(self: *Reader) !u32 {
        if (self.at + 4 > self.b.len) return error.short_packet;
        var v: u32 = 0;
        for i in [0..4) { v |= (self.b[self.at + i] as u32) << (8 * i); }
        self.at += 4;
        return v;
    }

    pub fn int8(self: *Reader) !u64 {
        if (self.at + 8 > self.b.len) return error.short_packet;
        var v: u64 = 0;
        for i in [0..8) { v |= (self.b[self.at + i] as u64) << (8 * i); }
        self.at += 8;
        return v;
    }

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.at + n > self.b.len) return error.short_packet;
        const s = self.b[self.at .. self.at + n];
        self.at += n;
        return s;
    }

    pub fn rest(self: *Reader) []const u8 {
        const s = self.b[self.at..];
        self.at = self.b.len;
        return s;
    }

    pub fn cstr(self: *Reader) ![]const u8 {
        var i = self.at;
        while (i < self.b.len) : (i += 1) {
            if (self.b[i] == 0) {
                const s = self.b[self.at..i];
                self.at = i + 1;
                return s;
            }
        }
        return error.short_packet;
    }

    /// 长度编码整数；0xfb 是 NULL（返回 null）
    pub fn lenenc(self: *Reader) !?u64 {
        const f = try self.int1();
        if (f < 251) return f as u64;
        if (f == 0xfb) return null;
        if (f == 0xfc) return (try self.int2()) as u64;
        if (f == 0xfd) return (try self.int3()) as u64;
        if (f == 0xfe) return try self.int8();
        return error.bad_lenenc;
    }

    /// 长度编码字符串；NULL 是 null
    pub fn lenenc_str(self: *Reader) !?[]const u8 {
        const n = (try self.lenenc()) ?? return null;
        return try self.take(n as usize);
    }
};

// ---------------------------------------------------------------- 认证

/// mysql_native_password：SHA1(pw) XOR SHA1(nonce ++ SHA1(SHA1(pw)))；密码空是空串
pub fn native_password(out: *[20]u8, password: []const u8, nonce: []const u8) []const u8 {
    if (password.len == 0) return out[0..0];
    const s1 = Sha1.hash(password);
    const s2 = Sha1.hash(&s1);
    var h = Sha1.init();
    h.update(nonce);
    h.update(&s2);
    const s3 = h.final();
    for i in [0..20) { out[i] = s1[i] ^ s3[i]; }
    return out[0..20];
}

/// caching_sha2_password 的快速认证：SHA256(pw) XOR SHA256(SHA256(SHA256(pw)) ++ nonce)
pub fn caching_sha2_password(out: *[32]u8, password: []const u8, nonce: []const u8) []const u8 {
    if (password.len == 0) return out[0..0];
    const h1 = Sha256.hash(password);
    const h2 = Sha256.hash(&h1);
    var h = Sha256.init();
    h.update(&h2);
    h.update(nonce);
    const h3 = h.final();
    for i in [0..32) { out[i] = h1[i] ^ h3[i]; }
    return out[0..32];
}

// ---------------------------------------------------------------- 服务器的包

/// 握手包 v10（服务器先发）
pub const Handshake = struct {
    protocol: u8,
    version: []const u8,
    connection_id: u32,
    nonce: [20]u8, // 两段 scramble 拼起来的前 20 个字节
    capabilities: u32,
    charset: u8,
    status: u16,
    auth_plugin: []const u8,
};

pub fn parse_handshake(body: []const u8) !Handshake {
    var r = Reader{ .b = body };
    var h: Handshake = undefined;
    h.protocol = try r.int1();
    if (h.protocol != 10) return error.unsupported_protocol;
    h.version = try r.cstr();
    h.connection_id = try r.int4();
    const p1 = try r.take(8);
    _ = try r.int1(); // 填充
    var caps = try r.int2() as u32;
    h.charset = try r.int1();
    h.status = try r.int2();
    caps |= (try r.int2() as u32) << 16;
    h.capabilities = caps;
    const alen = try r.int1();
    _ = try r.take(10); // 保留
    for i in [0..8) { h.nonce[i] = p1[i]; }
    // 第二段：max(13, alen - 8) 个字节，最后一个是 0
    var n2: usize = if (alen > 8) (alen as usize) - 8 else 13;
    if (n2 < 13) n2 = 13;
    const p2 = try r.take(n2);
    for i in [0..12) { h.nonce[8 + i] = p2[i]; }
    h.auth_plugin = if ((caps & client_plugin_auth) != 0) (r.cstr() catch r.rest()) else "";
    return h;
}

pub const client_long_password: u32 = 0x1;
/// UPDATE 的影响行数按“对上的行”算（不是“值真变了的行”），同 PG、SQLite（MySQL 官方的 Connector/J 默认也开）
pub const client_found_rows: u32 = 0x2;
pub const client_protocol_41: u32 = 0x200;
pub const client_transactions: u32 = 0x2000;
pub const client_secure_connection: u32 = 0x8000;
pub const client_multi_results: u32 = 0x20000;
pub const client_plugin_auth: u32 = 0x80000;
pub const client_connect_with_db: u32 = 0x8;
pub const client_ssl: u32 = 0x800;
pub const client_deprecate_eof: u32 = 0x1000000;

/// 结束包的状态位：后面还有结果（CALL 存储过程的多个结果集）
pub const server_more_results_exists: u16 = 0x0008;

/// OK 包（0x00）：影响行数、最后插入的 id、状态、警告数
pub const Ok = struct { affected_rows: u64, last_insert_id: u64, status: u16, warnings: u16 };

pub fn parse_ok(body: []const u8) !Ok {
    var r = Reader{ .b = body };
    _ = try r.int1();
    const ar = (try r.lenenc()) ?? 0;
    const li = (try r.lenenc()) ?? 0;
    const st = try r.int2();
    const w = try r.int2();
    return .{ .affected_rows = ar, .last_insert_id = li, .status = st, .warnings = w };
}

/// ERR 包（0xff）：错误码、SQLSTATE（5 个字节，没有是空）、说明
pub const Err = struct { code: u16, state: []const u8, message: []const u8 };

pub fn parse_err(body: []const u8) !Err {
    var r = Reader{ .b = body };
    _ = try r.int1();
    const code = try r.int2();
    var state: []const u8 = "";
    if (r.at < body.len and body[r.at] == '#') {
        _ = try r.int1();
        state = try r.take(5);
    }
    return .{ .code = code, .state = state, .message = r.rest() };
}

fn hex(out: []u8, s: []const u8) []const u8 {
    const digits = "0123456789abcdef";
    for b, i in s, [0..) {
        out[2 * i] = digits[(b >> 4) as usize];
        out[2 * i + 1] = digits[(b & 15) as usize];
    }
    return out[0 .. 2 * s.len];
}

test "认证的加密：和 Python hashlib 算的一样" {
    var nonce: [20]u8 = undefined;
    for i in [0..20) { nonce[i] = (i + 1) as u8; }
    var o1: [20]u8 = undefined;
    var o2: [32]u8 = undefined;
    var hx: [64]u8 = undefined;
    try #expect(hex(&hx, native_password(&o1, "secret", &nonce)) == "b32bb3a583e1340c0a1108d58b1be49781ad8c2f");
    try #expect(hex(&hx, caching_sha2_password(&o2, "secret", &nonce))
        == "746ebe205d56a0707acb3e796e834e0dd7b1d61743b26bd5202c7a623230c7c9");
    try #expect(native_password(&o1, "", &nonce).len == 0);
}

test "包的切分、lenenc、COM_QUERY" {
    var w = Writer.init(testing.allocator());
    defer w.deinit();
    w.com_query("select 1");
    const b = w.bytes();
    try #expect(b.len == 4 + 1 + 8 and b[0] == 9 and b[3] == 0 and b[4] == 0x03);
    var used: usize = 0;
    try #expect(frame(b[0..6], &used) == null);
    const p = frame(b, &used).!;
    try #expect(used == b.len and p.body[0] == 3);
    w.clear();
    w.lenenc(250);
    w.lenenc(300);
    w.lenenc(70000);
    w.lenenc(5_000_000_000);
    var r = Reader{ .b = w.bytes() };
    try #expect((try r.lenenc()).! == 250);
    try #expect((try r.lenenc()).! == 300);
    try #expect((try r.lenenc()).! == 70000);
    try #expect((try r.lenenc()).! == 5_000_000_000);
    const nul = [_]u8{0xfb};
    var rn = Reader{ .b = nul[0..] };
    try #expect((try rn.lenenc()) == null);
}

test "OK 和 ERR 包" {
    const ok = [_]u8{ 0x00, 0x03, 0x07, 0x02, 0x00, 0x01, 0x00 };
    const o = try parse_ok(ok[0..]);
    try #expect(o.affected_rows == 3 and o.last_insert_id == 7 and o.status == 2 and o.warnings == 1);
    const e = "\xff\x28\x04#42S02Table 'x.y' doesn't exist";
    const er = try parse_err(e);
    try #expect(er.code == 1064 and er.state == "42S02" and er.message == "Table 'x.y' doesn't exist");
}
