//*
PostgreSQL 线协议 v3 的编解码（纯字节，不碰网络，能单独测）：协议文档 `protocol-message-formats`，参考 pg.zig、rust-postgres 的 postgres-protocol。
前端消息：Startup / SSLRequest / CancelRequest 没有类型字节，别的是 类型字节 + int32 长度（含自己、不含类型字节）+ 内容；整数一律大端。
*//

import std.core.collections.{List};
import std.core.mem;
import std.core.fmt;
import std.core.testing;

// ---------------------------------------------------------------- 写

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

    /// 开一条消息：写类型字节和占位的长度，返回长度的位置（给 end）；kind == 0 是没有类型字节的（Startup 这几个）
    pub fn begin(self: *Writer, kind: u8) usize {
        if (kind != 0) self.buf.push(kind);
        const at = self.buf.items.len;
        self.int32(0);
        return at;
    }

    /// 回填长度
    pub fn end(self: *Writer, at: usize) void {
        const n: u32 = (self.buf.items.len - at) as u32;
        self.buf.items[at] = ((n >> 24) & 0xff) as u8;
        self.buf.items[at + 1] = ((n >> 16) & 0xff) as u8;
        self.buf.items[at + 2] = ((n >> 8) & 0xff) as u8;
        self.buf.items[at + 3] = (n & 0xff) as u8;
    }

    pub fn int8(self: *Writer, v: u8) void {
        self.buf.push(v);
    }

    pub fn int16(self: *Writer, v: u16) void {
        self.buf.push(((v >> 8) & 0xff) as u8);
        self.buf.push((v & 0xff) as u8);
    }

    pub fn int32(self: *Writer, v: u32) void {
        self.buf.push(((v >> 24) & 0xff) as u8);
        self.buf.push(((v >> 16) & 0xff) as u8);
        self.buf.push(((v >> 8) & 0xff) as u8);
        self.buf.push((v & 0xff) as u8);
    }

    pub fn raw(self: *Writer, s: []const u8) void {
        self.buf.append_slice(s);
    }

    /// 以 0 结尾的字符串
    pub fn cstr(self: *Writer, s: []const u8) void {
        self.buf.append_slice(s);
        self.buf.push(0);
    }

    // ---- 前端消息

    /// StartupMessage：协议 3.0，后面是 名字\0值\0 …\0
    /// extra：另外的运行时参数（名字、值），如 statement_timeout、application_name——服务器当这个会话的 SET 用
    pub fn startup(self: *Writer, user: []const u8, database: []const u8, extra: []const [2][]const u8) void {
        const at = self.begin(0);
        self.int32(196608); // 3.0
        self.cstr("user");
        self.cstr(user);
        if (database.len != 0) {
            self.cstr("database");
            self.cstr(database);
        }
        self.cstr("client_encoding");
        self.cstr("UTF8");
        for kv in extra {
            self.cstr(kv[0]);
            self.cstr(kv[1]);
        }
        self.int8(0);
        self.end(at);
    }

    /// SSLRequest：协议号 80877103，服务器回一个字节 'S'（可以）或 'N'
    pub fn ssl_request(self: *Writer) void {
        const at = self.begin(0);
        self.int32(80877103);
        self.end(at);
    }

    /// CancelRequest（另开一条连接发）
    pub fn cancel_request(self: *Writer, pid: u32, secret: u32) void {
        const at = self.begin(0);
        self.int32(80877102);
        self.int32(pid);
        self.int32(secret);
        self.end(at);
    }

    /// 简单查询（没有参数、结果是文本）
    pub fn query(self: *Writer, sql: []const u8) void {
        const at = self.begin('Q');
        self.cstr(sql);
        self.end(at);
    }

    /// Parse：name 是预编译语句名（空是未命名的），param_oids 空是让服务器自己推
    pub fn parse(self: *Writer, name: []const u8, sql: []const u8, param_oids: []const u32) void {
        const at = self.begin('P');
        self.cstr(name);
        self.cstr(sql);
        self.int16(param_oids.len as u16);
        for o in param_oids { self.int32(o); }
        self.end(at);
    }

    /// Bind 的头：门户名、语句名、参数的格式（0 文本 / 1 二进制，逐个）；之后逐个写参数（param / param_null），最后 bind_end 写结果的格式
    pub fn bind_begin(
        self: *Writer, portal: []const u8, statement: []const u8, param_formats: []const u16, nparams: u16
    ) usize {
        const at = self.begin('B');
        self.cstr(portal);
        self.cstr(statement);
        self.int16(param_formats.len as u16);
        for f in param_formats { self.int16(f); }
        self.int16(nparams);
        return at;
    }

    pub fn param(self: *Writer, v: []const u8) void {
        self.int32(v.len as u32);
        self.raw(v);
    }

    pub fn param_null(self: *Writer) void {
        self.int32(0xffff_ffff);
    }

    /// 结果列的格式：一个值是全部同一种（1 = 二进制）
    pub fn bind_end(self: *Writer, at: usize, result_format: u16) void {
        self.int16(1);
        self.int16(result_format);
        self.end(at);
    }

    /// Describe：'S' 语句 / 'P' 门户
    pub fn describe(self: *Writer, what: u8, name: []const u8) void {
        const at = self.begin('D');
        self.int8(what);
        self.cstr(name);
        self.end(at);
    }

    /// Execute：max_rows 0 是全要
    pub fn execute(self: *Writer, portal: []const u8, max_rows: u32) void {
        const at = self.begin('E');
        self.cstr(portal);
        self.int32(max_rows);
        self.end(at);
    }

    pub fn close(self: *Writer, what: u8, name: []const u8) void {
        const at = self.begin('C');
        self.int8(what);
        self.cstr(name);
        self.end(at);
    }

    pub fn sync(self: *Writer) void {
        const at = self.begin('S');
        self.end(at);
    }

    pub fn flush_msg(self: *Writer) void {
        const at = self.begin('H');
        self.end(at);
    }

    pub fn terminate(self: *Writer) void {
        const at = self.begin('X');
        self.end(at);
    }

    /// PasswordMessage / SASLInitialResponse / SASLResponse 的外壳（内容自己拼）
    pub fn password(self: *Writer, p: []const u8) void {
        const at = self.begin('p');
        self.cstr(p);
        self.end(at);
    }

    pub fn sasl_initial(self: *Writer, mechanism: []const u8, data: []const u8) void {
        const at = self.begin('p');
        self.cstr(mechanism);
        self.int32(data.len as u32);
        self.raw(data);
        self.end(at);
    }

    pub fn sasl_response(self: *Writer, data: []const u8) void {
        const at = self.begin('p');
        self.raw(data);
        self.end(at);
    }
};

// ---------------------------------------------------------------- 读

/// 一条后端消息：类型字节和内容（不含长度）
pub const Message = struct { kind: u8, body: []const u8 };

/// 从缓冲里切一条完整的消息；不够一条返回 null（要再读），consumed 是用掉的字节数
pub fn frame(buf: []const u8, consumed: *usize) ?Message {
    if (buf.len < 5) return null;
    const n = be32(buf[1..5]) as usize;
    if (n < 4) return null;
    if (buf.len < 1 + n) return null;
    consumed.* = 1 + n;
    return .{ .kind = buf[0], .body = buf[5 .. 1 + n] };
}

pub fn be32(b: []const u8) u32 {
    return ((b[0] as u32) << 24) | ((b[1] as u32) << 16) | ((b[2] as u32) << 8) | (b[3] as u32);
}

pub fn be16(b: []const u8) u16 {
    return ((b[0] as u16) << 8) | (b[1] as u16);
}

/// 消息内容的游标：越界是 error.short_message
pub const Reader = struct {
    b: []const u8,
    at: usize = 0,

    pub fn int8(self: *Reader) !u8 {
        if (self.at + 1 > self.b.len) return error.short_message;
        const v = self.b[self.at];
        self.at += 1;
        return v;
    }

    pub fn int16(self: *Reader) !u16 {
        if (self.at + 2 > self.b.len) return error.short_message;
        const v = be16(self.b[self.at..]);
        self.at += 2;
        return v;
    }

    pub fn int32(self: *Reader) !u32 {
        if (self.at + 4 > self.b.len) return error.short_message;
        const v = be32(self.b[self.at..]);
        self.at += 4;
        return v;
    }

    pub fn take(self: *Reader, n: usize) ![]const u8 {
        if (self.at + n > self.b.len) return error.short_message;
        const s = self.b[self.at .. self.at + n];
        self.at += n;
        return s;
    }

    pub fn rest(self: *Reader) []const u8 {
        const s = self.b[self.at..];
        self.at = self.b.len;
        return s;
    }

    /// 以 0 结尾的字符串（不含 0）
    pub fn cstr(self: *Reader) ![]const u8 {
        var i = self.at;
        while (i < self.b.len) : (i += 1) {
            if (self.b[i] == 0) {
                const s = self.b[self.at..i];
                self.at = i + 1;
                return s;
            }
        }
        return error.short_message;
    }

    /// DataRow 里的一个值：长度 -1 是 NULL（返回 null）
    pub fn value(self: *Reader) !?[]const u8 {
        const n = try self.int32();
        if (n == 0xffff_ffff) return null;
        return try self.take(n as usize);
    }
};

/// ErrorResponse / NoticeResponse 的字段（'S' 严重度、'C' SQLSTATE、'M' 说明、'D' 细节、'H' 提示、'P' 位置……）；要哪个字段传哪个字节
pub fn error_field(body: []const u8, code: u8) ?[]const u8 {
    var r = Reader{ .b = body };
    while (true) {
        const t = r.int8() catch return null;
        if (t == 0) return null;
        const v = r.cstr() catch return null;
        if (t == code) return v;
    }
}

test "Startup 的字节" {
    var w = Writer.init(testing.allocator());
    defer w.deinit();
    w.startup("ada", "db", &.{});
    const b = w.bytes();
    try #expect(be32(b[0..4]) as usize == b.len);
    try #expect(be32(b[4..8]) == 196608);
    try #expect(b[8..13] == "user\x00");
    try #expect(b[b.len - 1] == 0);
}

test "SSLRequest 和 Sync 的字节" {
    var w = Writer.init(testing.allocator());
    defer w.deinit();
    w.ssl_request();
    try #expect(w.bytes().len == 8);
    try #expect(be32(w.bytes()[4..8]) == 80877103);
    w.clear();
    w.sync();
    try #expect(w.bytes().len == 5 and w.bytes()[0] == 'S' and be32(w.bytes()[1..5]) == 4);
}

test "Bind 的参数和 NULL" {
    var w = Writer.init(testing.allocator());
    defer w.deinit();
    const fmts = [_]u16{ 1, 0 };
    const at = w.bind_begin("", "s1", fmts[0..], 2);
    w.param("ab");
    w.param_null();
    w.bind_end(at, 1);
    const b = w.bytes();
    try #expect(b[0] == 'B');
    try #expect(be32(b[1..5]) as usize == b.len - 1);
    var m: usize = 0;
    const msg = frame(b, &m).!;
    try #expect(m == b.len and msg.kind == 'B');
    var r = Reader{ .b = msg.body };
    try #expect((try r.cstr()) == "");
    try #expect((try r.cstr()) == "s1");
    try #expect((try r.int16()) == 2);
}

test "frame 不够一条时是 null，Reader 读 DataRow" {
    // DataRow：2 列，"hi" 和 NULL
    const row = [_]u8{ 'D', 0, 0, 0, 16, 0, 2, 0, 0, 0, 2, 'h', 'i', 0xff, 0xff, 0xff, 0xff };
    var used: usize = 0;
    try #expect(frame(row[0..10], &used) == null);
    const m = frame(row[0..], &used).!;
    try #expect(used == row.len and m.kind == 'D');
    var r = Reader{ .b = m.body };
    try #expect((try r.int16()) == 2);
    try #expect((try r.value()).! == "hi");
    try #expect((try r.value()) == null);
}

test "ErrorResponse 的字段" {
    const body = "SERROR\x00C42P01\x00Mrelation \"t\" does not exist\x00\x00";
    try #expect(error_field(body, 'C').! == "42P01");
    try #expect(error_field(body, 'M').! == "relation \"t\" does not exist");
    try #expect(error_field(body, 'D') == null);
}

/// 切片写成 PostgreSQL 的数组字面量（文本）：当一个文本参数传，SQL 里转成数组类型用，例如
/// `conn.query_params("select * from t where id = any($1::int8[])", &.{ array_text(a, ids) })`。
/// 元素是整数、浮点、布尔、字符串（一律加双引号，\ 和 " 前面加 \）、?T（null 写 NULL）
pub fn array_text(a: mem.Allocator, items: []const $T) []const u8 {
    var out = List(u8).init(a);
    out.push('{');
    for x, i in items, [0..) {
        if (i != 0) out.push(',');
        element_text(&out, x);
    }
    out.push('}');
    return out.to_owned_slice();
}

fn element_text(out: *List(u8), x: $E) void {
    const k = #type_kind(E);
    if (k == .optional) {
        if (x) |v| element_text(out, v) else out.append_slice("NULL");
    } else if (k == .bool) {
        out.push(if (x) 't' else 'f');
    } else if (k == .int or k == .float) {
        var buf: [64]u8 = undefined;
        out.append_slice(fmt.buf_print(&buf, $"{x}") catch "");
    } else if (E == []const u8 or E == []u8) {
        out.push('"');
        for ch in x {
            if (ch == '"' or ch == '\\') out.push('\\');
            out.push(ch);
        }
        out.push('"');
    } else {
        #compile_error("postgres.array_text: elements are integers, floats, bools, strings or ?T of those");
    }
}

test "数组字面量：整数、字符串（引号、反斜杠、逗号）、NULL、空数组" {
    const a = testing.allocator();
    const ints = array_text(a, &[_]i64{ 1, -2, 30 });
    defer mem.free(a, ints);
    try #expect(ints == "{1,-2,30}");
    const strs = array_text(a, &[_]?[]const u8{ "a,b", "q\"t", "back\\slash", null });
    defer mem.free(a, strs);
    try #expect(strs == "{\"a,b\",\"q\\\"t\",\"back\\\\slash\",NULL}");
    const none = array_text(a, &[_]i32{});
    defer mem.free(a, none);
    try #expect(none == "{}");
}
