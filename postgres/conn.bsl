//*
PostgreSQL 连接：TCP（std.io.net，阻塞或事件的 Io 都行）、启动、认证（明文、SCRAM-SHA-256；md5）、简单查询。
参考：协议文档、rust-postgres 的 tokio-postgres/connect_raw.rs、pgx 的 pgconn。

    var c = try Conn.connect(a, io, io.Address.localhost(55432), .{ .user = "basalt", .password = "basalt", .database = "basalt" });
    defer c.close();
    var r = try c.query("select 1, 'x'");      // 简单查询：结果是文本
    defer r.deinit();
*//

import std.core.collections.{List};
import std.core.hex;
import std.core.mem;
import std.io;
import std.tls;
import sql as db; // 统一抽象（契约、参数值、行解码）：本包里照旧叫 db
import std.core.fmt;
import std.diag;
import std.crypto.{random_bytes, Md5};
import std.core.base64;
import .protocol.{Writer, Reader, Message, frame, error_field};
import .scram.{Scram};

/// TLS：连上先发 SSLRequest，服务器同意就握手（服务器不支持是 error.tls_unsupported）。
/// host 是证书上的主机名（SNI 和主机名校验）；roots 不给就用系统的根证书，自签的服务器给一个装了它证书的 RootStore.roots()
pub const TlsOptions = struct {
    host: []const u8,
    roots: ?*const tls.x509.Roots = null,
};

pub const Options = struct {
    user: []const u8,
    password: []const u8 = "",
    database: []const u8 = "",
    tls: ?TlsOptions = null,
    statement_cache: u32 = 64, // 带参数的查询缓存多少条命名的预备语句（同样的 SQL 文本只 Parse 一次）；0 是不缓存（每次用未命名的）
    statement_timeout_ms: u32 = 0, // 一条语句最多跑多久（服务器的 statement_timeout，超时报 SQLSTATE 57014）；0 是不限
    application_name: []const u8 = "", // 服务器的 pg_stat_activity 里看到的名字
};

// 缓存里的一条预备语句：SQL 文本是键，服务器里的名字是 s0、s1 …（每次新建都换新名字，旧的 Close 了再用不会撞）
const Cached = struct { sql: []u8, name: []u8, used: u64 };

/// 简单查询的结果：全是文本；cells[行 * ncols + 列]，NULL 是 null
pub const Result = struct {
    a: mem.Allocator,
    ncols: usize = 0,
    names: List([]const u8),
    cells: List(?[]const u8),
    kinds: List(db.Kind), // 各列的类型
    tag: []const u8 = "", // CommandComplete 的命令标签，如 "SELECT 1"

    pub fn deinit(self: *Result) void {
        for n in self.names.items { mem.free(self.a, n); }
        for c in self.cells.items { if (c) |v| mem.free(self.a, v); }
        if (self.tag.len != 0) mem.free(self.a, self.tag);
        self.names.deinit();
        self.cells.deinit();
        self.kinds.deinit();
    }

    pub fn rows(self: *const Result) usize {
        return if (self.ncols == 0) 0 else self.cells.items.len / self.ncols;
    }

    pub fn get(self: *const Result, row: usize, col: usize) ?[]const u8 {
        return self.cells.items[row * self.ncols + col];
    }

    /// 命令标签（"UPDATE 3"、"DELETE 0"、"INSERT 0 2"）最后的数：影响的行数；SELECT 是行数，DDL 是 0
    pub fn affected_rows(self: *const Result) u64 {
        return tag_count(self.tag);
    }

    /// 第 row 行按位置解码成 Row（sql.decode：字段顺序就是列顺序；文本和字节的切片指着结果里的拷贝，到 deinit 前有效）
    pub fn decode(self: *const Result, Row: type, row: usize) !Row {
        const ref = RowRef{ .res = self, .row = row };
        return db.decode(Row, &ref);
    }

    /// 同 decode，再把紧接着的一列读成 Key（嵌套投影：主查询多选的父键、子查询多选的外键）
    pub fn decode_keyed(self: *const Result, Row: type, Key: type, row: usize) !db.Keyed(Row, Key) {
        const ref = RowRef{ .res = self, .row = row };
        return db.decode_keyed(Row, Key, &ref);
    }
};

const RowRef = struct {
    res: *const Result,
    row: usize,

    pub fn column(self: *const RowRef, T: type, i: i32) !T {
        const cell = self.res.get(self.row, i as usize);
        return if (T == db.Value) db.value_in(self.res.kinds.items[i as usize], cell) else db.parse_text(T, cell);
    }
};

// 命令标签最后的数
fn tag_count(tag: []const u8) u64 {
    var n: u64 = 0;
    var mult: u64 = 1;
    var i = tag.len;
    while (i > 0 and tag[i - 1] >= '0' and tag[i - 1] <= '9') {
        i -= 1;
        n += (tag[i] - '0') as u64 * mult;
        mult *= 10;
    }
    return n;
}

/// COPY … FROM STDIN 的写入器（Conn.copy_in）
pub const CopyIn = struct {
    conn: *Conn,

    /// 写一段数据（可以是半行：服务器按字节流拼）；攒到 64 KiB 发一次
    pub fn write(self: *CopyIn, data: []const u8) !void {
        const c = self.conn;
        var rest = data;
        while (rest.len > 0) {
            const n = #min(rest.len, 1 << 20); // 一条 CopyData 不要太大
            const at = c.w.begin('d');
            c.w.raw(rest[0..n]);
            c.w.end(at);
            rest = rest[n..];
            if (c.w.bytes().len >= 64 * 1024) try c.flush();
        }
    }

    /// 发 CopyDone、等服务器做完：导入的行数（数据不对时报 server_error，error_message 里是哪一行）
    pub fn finish(self: *CopyIn) !u64 {
        const c = self.conn;
        const at = c.w.begin('c');
        c.w.end(at);
        try c.flush();
        return c.copy_result();
    }

    /// 发 CopyFail：服务器丢掉这次导入（一行都不进），连接接着能用
    pub fn abort(self: *CopyIn, reason: []const u8) !void {
        try self.conn.copy_fail(reason);
        if (self.conn.copy_result()) |_| {} else |e| {
            if (e != error.server_error) return e; // CopyFail 以后服务器必然回一个错：是预料中的
        }
    }
};

/// COPY … TO STDOUT 的读取器（Conn.copy_out）
pub const CopyOut = struct {
    conn: *Conn,
    rows: u64 = 0, // 读完以后：导出的行数
    done: bool = false,
    failed: bool = false,

    /// 下一段数据（下一次 next 前有效）；读完给 null
    pub fn next(self: *CopyOut) !?[]const u8 {
        if (self.done) return null;
        while (true) {
            const m = try self.conn.read_message();
            switch (m.kind) {
                'd' => return m.body,
                'C' => {
                    var r = Reader{ .b = m.body };
                    self.rows = tag_count(r.cstr() catch "");
                },
                'E' => {
                    self.conn.remember_error(m.body);
                    self.failed = true;
                },
                'Z' => {
                    self.done = true;
                    if (self.failed) try self.conn.failed();
                    return null;
                },
                else => {}, // CopyDone
            }
        }
    }

    pub fn deinit(self: *CopyOut) void {
        while (!self.done) {
            _ = self.next() catch break;
        }
    }
};

/// LISTEN 收到的一条通知（字符串归它：deinit 放掉）
pub const Notification = struct {
    pid: u32, // 发通知的后端进程
    channel: []u8,
    payload: []u8,

    pub fn deinit(self: *Notification, a: mem.Allocator) void {
        mem.free(a, self.channel);
        mem.free(a, self.payload);
    }
};

/// 流式的结果（Conn.stream_params；也是统一契约的结果游标 sql.Rows）：next() 从连接上读下一条 DataRow，
/// 当前行的值放在 cells 里（指着收包的缓冲，下一次 next 前有效）。读到 ReadyForQuery 是完；中途出错（ErrorResponse）
/// 照样读到 ReadyForQuery 再报 server_error。deinit 把没读完的读掉，连接回到能发下一条的状态
pub const Stream = struct {
    conn: *Conn,
    cached: ?usize,
    cells: List(?[]const u8),
    kinds: List(db.Kind), // 各列的类型（RowDescription）：bytea 的读到 \x 十六进制解成字节
    head: []u8 = &.{}, // RowDescription 的一份：列名从里面取
    buf: []u8 = &.{}, // 当前行 bytea 列解出来的字节（下一次 next 前有效）
    affected: u64 = 0, // 读完以后：命令标签里的行数（SELECT 是行数）
    done: bool = false,

    pub fn next(self: *Stream) !bool {
        if (self.done) return false;
        var failed = false;
        while (true) {
            const m = try self.conn.read_message();
            if (m.kind == 'D') { // DataRow
                if (failed) continue;
                self.cells.clear();
                var r = Reader{ .b = m.body };
                const n = try r.int16();
                for i in [0..n) {
                    _ = i;
                    self.cells.push(try r.value());
                }
                try self.unhex();
                return true;
            } else if (m.kind == 'T') { // RowDescription：记下各列的类型
                self.kinds.clear();
                self.drop_head();
                self.head = mem.dupe(self.conn.a, u8, m.body);
                var r = Reader{ .b = m.body };
                const n = try r.int16();
                for i in [0..n) {
                    _ = i;
                    _ = try r.cstr();
                    _ = try r.take(6); // 表 oid、列号
                    self.kinds.push(kind_of(try r.int32()));
                    _ = try r.take(8); // 长度、修饰、格式
                }
            } else if (m.kind == 'C') {
                var r = Reader{ .b = m.body };
                self.affected = tag_count(r.cstr() catch ""); // 标签指着收包的缓冲：当场解析
            } else if (m.kind == 'E') {
                self.conn.remember_error(m.body);
                failed = true;
            } else if (m.kind == 'Z') {
                self.done = true;
                if (!failed) self.conn.wire.watch.off();
                if (failed) {
                    if (self.cached) |i| self.conn.forget(i);
                    try self.conn.failed();
                }
                return false;
            }
        }
    }

    pub fn column(self: *const Stream, T: type, i: i32) !T {
        const k = i as usize;
        const cell = if (k < self.cells.items.len) self.cells.items[k] else null;
        if (T == db.Value) return db.value_in(if (k < self.kinds.items.len) self.kinds.items[k] else .text, cell);
        return db.parse_text(T, cell);
    }

    /// 有几列（第一次 next 以后有）
    pub fn column_count(self: *const Stream) usize {
        return self.kinds.items.len;
    }

    /// 第 i 列的名字（deinit 前有效）
    pub fn column_name(self: *const Stream, i: usize) []const u8 {
        if (i >= self.kinds.items.len) return "";
        var r = Reader{ .b = self.head[2..] };
        for _ in [0..i) {
            _ = r.cstr() catch return "";
            _ = r.take(18) catch return "";
        }
        return r.cstr() catch "";
    }

    fn drop_head(self: *Stream) void {
        if (self.head.len != 0) mem.free(self.conn.a, self.head);
        self.head = &.{};
    }

    // 当前行的 bytea 列：\x 十六进制解进 buf（一次分够，几列的切片都指着它）
    fn unhex(self: *Stream) !void {
        var total: usize = 0;
        for k, i in self.kinds.items, [0..) {
            if (k == .bytes and i < self.cells.items.len) {
                if (self.cells.items[i]) |v| total += bytea_len(v);
            }
        }
        if (total == 0) return;
        const a = self.conn.a;
        if (total > self.buf.len) {
            if (self.buf.len != 0) mem.free(a, self.buf);
            self.buf = mem.alloc(a, u8, total);
        }
        var at: usize = 0;
        for k, i in self.kinds.items, [0..) {
            if (k != .bytes or i >= self.cells.items.len) continue;
            const v = self.cells.items[i] ?? continue;
            const out = try bytea_decode(self.buf[at..], v);
            self.cells.items[i] = out;
            at += out.len;
        }
    }

    pub fn deinit(self: *Stream) void {
        while (!self.done) {
            _ = self.next() catch break;
        }
        self.cells.deinit();
        self.kinds.deinit();
        self.drop_head();
        if (self.buf.len != 0) mem.free(self.conn.a, self.buf);
    }
};

pub const Cursor = Stream;

const bytea_oid: u32 = 17;

// 类型的 oid（pg_type.dat，内建类型的编号固定）→ 哪一类；没列的都当文字
fn kind_of(oid: u32) db.Kind {
    return switch (oid) {
        bytea_oid => .bytes,
        16 => .boolean,
        20, 21, 23, 26 => .int, // int8、int2、int4、oid
        700, 701 => .float,
        1700 => .decimal,
        1082 => .date,
        1083 => .time,
        1114, 1184 => .datetime, // timestamp、timestamptz
        2950 => .uuid,
        else => .text,
    };
}

// bytea 的文本是不是默认的 hex 写法（\x0a1b…）；不是的（bytea_output = escape）原样当字节
fn is_hex_bytea(v: []const u8) bool {
    return v.len >= 2 and v[0] == '\\' and v[1] == 'x';
}

// 解出来有几个字节
fn bytea_len(v: []const u8) usize {
    return if (is_hex_bytea(v)) (v.len - 2) / 2 else v.len;
}

// bytea 的文本解成字节，写进 out（要 bytea_len(v) 个字节）
fn bytea_decode(out: []u8, v: []const u8) ![]const u8 {
    if (!is_hex_bytea(v)) {
        mem.copy(out[0..v.len], v);
        return out[0..v.len];
    }
    return out[0 .. hex.decode(out, v[2..]) catch return error.bad_value];
}

const bool_text = db.BoolText{ .yes = "t", .no = "f", .hex_bytes = true };

/// Conn.cancel_token 给的：发一次取消请求，等服务器关掉这条连接（它转给那个后端以后才关，同 libpq）
pub const CancelToken = struct {
    addr: io.Address,
    pid: u32,
    secret: u32,

    pub fn cancel(self: CancelToken, a: mem.Allocator, stream_io: io.Io) !void {
        const sock = try io.TcpStream.connect(stream_io, self.addr);
        defer sock.close(stream_io);
        var w = Writer.init(a);
        defer w.deinit();
        w.cancel_request(self.pid, self.secret);
        try sock.write_all(stream_io, w.bytes());
        var end: [8]u8 = undefined;
        _ = sock.read_within(stream_io, &end, .from_secs(5)) catch 0;
    }
};

pub const Conn = struct {
    // 统一契约（sql.Conn）：结果游标的类型；新行的主键用 INSERT … RETURNING 拿（PostgreSQL 没有 last_insert_id）
    pub const Rows = Cursor;
    pub const returning = true;

    a: mem.Allocator,
    wire: *db.Wire(CancelToken), // 套接字的收发（放在堆上：Conn 是按值传的，TLS 连接里存着它的指针）
    // TLS 升级以后，包在 wire 外面
    secure: ?*tls.Conn = null,
    w: Writer,
    rbuf: List(u8), // 已收到还没切成消息的字节
    addr: io.Address, // 连的是哪（取消请求另开一条连接发到这里）
    pid: u32 = 0, // BackendKeyData：取消请求要带的后端进程号和密钥
    secret: u32 = 0,
    // 最近一条 ErrorResponse 的 SQLSTATE 和说明（出错时看）
    last_code: [5]u8 = undefined,
    last_message: List(u8),
    cache: List(Cached),
    cache_max: usize = 0,
    cache_clock: u64 = 0,
    cache_seq: u64 = 0,
    to_close: List([]u8), // 缓存里淘汰的、出错的语句名：下一条带参数的查询顺带发 Close
    notes: List(Notification), // LISTEN 收到的通知（NotificationResponse 什么时候都可能来：查询中途到的也先收在这里）

    pub fn connect(a: mem.Allocator, stream_io: io.Io, addr: io.Address, opts: Options) !Conn {
        const sock = try io.TcpStream.connect(stream_io, addr);
        const wire = mem.create(a, db.Wire(CancelToken));
        wire.* = .{ .a, .io = stream_io, .sock };
        var c = Conn{
            .a = a,
            .wire,
            .addr = addr,
            .w = Writer.init(a),
            .rbuf = List(u8).init(a),
            .last_message = List(u8).init(a),
            .cache = List(Cached).init(a),
            .to_close = List([]u8).init(a),
            .notes = List(Notification).init(a),
            .cache_max = opts.statement_cache as usize
        };
        errdefer c.close();
        if (opts.tls) |t| try c.upgrade_tls(t);
        var extra: [2][2][]const u8 = undefined;
        var n: usize = 0;
        var timeout_buf: [16]u8 = undefined;
        if (opts.statement_timeout_ms > 0) {
            extra[n] = .{ "statement_timeout", try fmt.buf_print(&timeout_buf, $"{opts.statement_timeout_ms}") };
            n += 1;
        }
        if (opts.application_name.len > 0) {
            extra[n] = .{ "application_name", opts.application_name };
            n += 1;
        }
        c.w.startup(opts.user, opts.database, extra[0..n]);
        try c.flush();
        try c.authenticate(opts);
        c.wire.token = c.cancel_token();
        return c;
    }

    // SSLRequest（8 字节：长度 8、代码 80877103）→ 服务器回一个字节：S 同意、N 不支持；同意就在套接字外面握手
    fn upgrade_tls(self: *Conn, t: TlsOptions) !void {
        const request = [_]u8{ 0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f };
        try self.wire.write(&request);
        var answer: [1]u8 = undefined;
        const n = try self.wire.read(&answer);
        if (n != 1 or answer[0] != 'S') return error.tls_unsupported;
        // 系统的根证书只在握手时要：握完就放
        var store = tls.RootStore.init(self.a);
        defer store.deinit();
        var sys_roots: tls.x509.Roots = undefined;
        if (t.roots == null) {
            store = try tls.RootStore.system(self.a);
            sys_roots = store.roots();
        }
        const roots = t.roots ?? &sys_roots;
        const secure = mem.create(self.a, tls.Conn);
        secure.* = tls.Conn.connect(self.a, self.wire.reader(), self.wire.writer(), .{
            .host = t.host,
            .roots
        }) catch |e| {
            mem.destroy(self.a, secure);
            return e;
        };
        self.secure = secure;
    }

    /// 取消这个连接上正在跑的查询用的令牌：值拷贝，可以交给别的线程（超时的看门狗、用户点“停止”）。
    /// 照协议另开一条连接发 CancelRequest；服务器尽力而为——被取消的查询报 SQLSTATE 57014（query_canceled），没在跑查询时什么都不发生
    pub fn cancel_token(self: *const Conn) CancelToken {
        return .{ .addr = self.addr, .pid = self.pid, .secret = self.secret };
    }

    pub fn close(self: *Conn) void {
        self.w.clear();
        self.w.terminate();
        self.flush() catch {};
        if (self.secure) |t| {
            t.close();
            t.deinit();
            mem.destroy(self.a, t);
        }
        self.wire.sock.close(self.wire.io);
        mem.destroy(self.a, self.wire);
        self.w.deinit();
        self.rbuf.deinit();
        self.last_message.deinit();
        for e in self.cache.items {
            mem.free(self.a, e.sql);
            mem.free(self.a, e.name);
        }
        self.cache.deinit();
        for n in self.to_close.items { mem.free(self.a, n); }
        self.to_close.deinit();
        for *n in self.notes.items { n.deinit(self.a); }
        self.notes.deinit();
    }

    fn flush(self: *Conn) !void {
        if (self.secure) |t| {
            try t.writer().write(self.w.bytes());
        } else {
            try self.wire.write(self.w.bytes());
        }
        self.w.clear();
    }

    fn fill(self: *Conn, buf: []u8) !usize {
        return if (self.secure) |t| t.reader().read(buf) else self.wire.read(buf);
    }

    // 语句失败了报什么：是我们叫停的报为什么停，违反约束、锁的几种分开报（sql/conn.bsl 的契约），别的是 server_error
    // （last_code 是 SQLSTATE）。服务器的说明附在错误上
    fn failed(self: *Conn) !noreturn {
        errdefer diag.error_about(self.error_message());
        const why = self.wire.watch.why;
        self.wire.watch.off();
        if (why) |e| return e;
        return switch (self.last_code[0..]) {
            "23505" => error.unique_violation,
            "23503" => error.foreign_key_violation,
            "23502" => error.not_null_violation,
            "23514" => error.check_violation,
            "40P01", "40001" => error.deadlock,
            "55P03" => error.lock_timeout,
            else => error.server_error,
        };
    }

    /// 统一契约：之后的 execute / cursor 最多跑多久、看着哪个 Canceler（sql 包的 wire.bsl）
    pub fn set_limit(self: *Conn, l: db.Limit) void {
        self.wire.watch.limit = l;
    }

    /// 读一条完整的消息（内容在下一次读之前有效）
    fn read_message(self: *Conn) !Message {
        return (try self.next_message(false)).!;
    }

    // stop_at_note：来了通知（收进 notes）就回来、给 null——空闲时等通知用，后面可能再没有别的消息
    fn next_message(self: *Conn, stop_at_note: bool) !?Message {
        // 上一条用掉的字节先去掉
        if (self.consumed != 0) {
            self.drop_front(self.consumed);
            self.consumed = 0;
        }
        while (true) {
            var used: usize = 0;
            if (frame(self.rbuf.items, &used)) |m| {
                if (m.kind == 'A') { // NotificationResponse：异步来的，收进 notes、接着读（调用的人只看到它等的那些消息）
                    try self.keep_notification(m.body);
                    self.drop_front(used);
                    if (stop_at_note) return null;
                    continue;
                }
                self.consumed = used;
                return m;
            }
            var tmp: [8192]u8 = undefined;
            const n = self.fill(&tmp) catch |e| return self.wire.watch.why ?? e; // TLS 那层只报 read_failed
            if (n == 0) return error.connection_closed;
            self.rbuf.append_slice(tmp[0..n]);
        }
    }
    consumed: usize = 0,

    fn drop_front(self: *Conn, n: usize) void {
        const rest = self.rbuf.items.len - n;
        for i in [0..rest) { self.rbuf.items[i] = self.rbuf.items[n + i]; }
        self.rbuf.items = self.rbuf.items[0..rest];
    }

    // NotificationResponse 的内容：发通知的后端进程号、频道、载荷（拷一份）
    fn keep_notification(self: *Conn, body: []const u8) !void {
        var r = Reader{ .b = body };
        const pid = try r.int32();
        const channel = try r.cstr();
        const payload = try r.cstr();
        self.notes.push(.{
            .pid = pid,
            .channel = mem.dupe(self.a, u8, channel),
            .payload = mem.dupe(self.a, u8, payload)
        });
    }

    /// LISTEN channel：之后别的连接 NOTIFY 这个频道，通知就会送到这个连接（频道名按标识符加引号）
    pub fn listen(self: *Conn, channel: []const u8) !void {
        try self.channel_command("LISTEN", channel);
    }

    /// UNLISTEN channel；channel 是 "*" 时退订全部
    pub fn unlisten(self: *Conn, channel: []const u8) !void {
        if (channel == "*") {
            var r = try self.query("UNLISTEN *");
            r.deinit();
            return;
        }
        try self.channel_command("UNLISTEN", channel);
    }

    fn channel_command(self: *Conn, verb: []const u8, channel: []const u8) !void {
        var text = List(u8).init(self.a);
        defer text.deinit();
        text.append_slice(verb);
        text.append_slice(" \"");
        for ch in channel {
            if (ch == '"') text.push('"'); // 标识符里的双引号写两个
            text.push(ch);
        }
        text.push('"');
        var r = try self.query(text.items);
        r.deinit();
    }

    /// 给频道发一条通知（pg_notify：载荷按参数传，不用拼 SQL）；事务里的到提交时才送出
    pub fn notify(self: *Conn, channel: []const u8, payload: []const u8) !void {
        var r = try self.query_params("select pg_notify($1, $2)", &.{ channel, payload });
        r.deinit();
    }

    /// 已经收到的通知里最早的一条（没有给 null，不等）；用完 n.deinit(a)
    pub fn take_notification(self: *Conn) ?Notification {
        if (self.notes.items.len == 0) return null;
        return self.notes.remove(0);
    }

    /// 等下一条通知：已经收到的先给，没有就从连接上读到来一条为止（一直等；要能停就从别的线程 close 连接）。
    /// 这期间连接上不能发别的查询；用完 n.deinit(a)
    pub fn wait_notification(self: *Conn) !Notification {
        self.wire.watch.off();
        while (self.notes.items.len == 0) {
            const m = (try self.next_message(true)) ?? break; // 'A' 收进 notes；空闲时别的只会是参数变了、提示
            switch (m.kind) {
                'S', 'N' => {},
                'E' => {
                    self.remember_error(m.body);
                    try self.failed();
                },
                else => return error.unexpected_message,
            }
        }
        return self.notes.remove(0);
    }

    fn remember_error(self: *Conn, body: []const u8) void {
        if (error_field(body, 'C')) |code| {
            for i in [0..5) { self.last_code[i] = if (i < code.len) code[i] else '0'; }
        }
        self.last_message.items = self.last_message.items[0..0];
        if (error_field(body, 'M')) |m| self.last_message.append_slice(m);
    }

    fn hex_lower(out: []u8, d: []const u8) void {
        const digits = "0123456789abcdef";
        for b, i in d, [0..) {
            out[2 * i] = digits[b >> 4];
            out[2 * i + 1] = digits[b & 15];
        }
    }

    fn authenticate(self: *Conn, opts: Options) !void {
        var scram: ?Scram = null;
        defer if (scram) |*s| s.deinit();
        while (true) {
            const m = try self.read_message();
            switch (m.kind) {
                'R' => {
                    var r = Reader{ .b = m.body };
                    const kind = try r.int32();
                    if (kind == 0) { // AuthenticationOk：后面是参数、后端密钥、ReadyForQuery
                        try self.startup_tail();
                        return;
                    } else if (kind == 5) { // md5：口令是 "md5" + hex(md5(hex(md5(密码 + 用户名)) + 盐))
                        const salt = try r.take(4);
                        var inner = Md5.init();
                        inner.update(opts.password);
                        inner.update(opts.user);
                        var hex1: [32]u8 = undefined;
                        const d1 = inner.final();
                        hex_lower(&hex1, &d1);
                        var outer = Md5.init();
                        outer.update(&hex1);
                        outer.update(salt);
                        var msg: [35]u8 = undefined;
                        msg[0] = 'm';
                        msg[1] = 'd';
                        msg[2] = '5';
                        const d2 = outer.final();
                        hex_lower(msg[3..35], &d2);
                        self.w.password(&msg);
                        try self.flush();
                    } else if (kind == 3) { // 明文
                        self.w.password(opts.password);
                        try self.flush();
                    } else if (kind == 10) { // SASL：服务器列出机制，找 SCRAM-SHA-256
                        var found = false;
                        while (true) {
                            const mech = try r.cstr();
                            if (mech.len == 0) break;
                            if (mech == "SCRAM-SHA-256") found = true;
                        }
                        if (!found) return error.unsupported_auth;
                        var raw: [18]u8 = undefined;
                        random_bytes(&raw);
                        var nonce: [24]u8 = undefined;
                        const enc = base64.encode(&nonce, &raw); // 可打印、不含逗号
                        scram = Scram.init(self.a, enc);
                        self.w.sasl_initial("SCRAM-SHA-256", scram.first());
                        try self.flush();
                    } else if (kind == 11) { // SASLContinue
                        var s = &scram.!;
                        try s.server_first(r.rest());
                        self.w.sasl_response(s.final(opts.password));
                        try self.flush();
                    } else if (kind == 12) { // SASLFinal：校验服务器的签名
                        try scram.!.verify(r.rest());
                    } else {
                        return error.unsupported_auth;
                    }
                },
                'E' => {
                    self.remember_error(m.body);
                    try self.failed();
                },
                else => {},
            }
        }
    }

    // AuthenticationOk 之后：S（参数）、K（后端密钥）、直到 Z（ReadyForQuery）
    fn startup_tail(self: *Conn) !void {
        while (true) {
            const m = try self.read_message();
            if (m.kind == 'K') {
                var r = Reader{ .b = m.body };
                self.pid = try r.int32();
                self.secret = try r.int32();
            } else if (m.kind == 'Z') {
                return;
            } else if (m.kind == 'E') {
                self.remember_error(m.body);
                try self.failed();
            }
        }
    }

    /// 简单查询（文本结果）；多条语句只收最后一条的结果
    /// 连接还活着没有：发一条空的简单查询（服务器回 EmptyQueryResponse、ReadyForQuery；PG 没有专门的 ping 消息，pgx 也这么做）。
    /// 池在借出前、空闲久了以后用它查；断了的是读写的错误
    pub fn ping(self: *Conn) !void {
        var r = try self.query("");
        r.deinit();
    }

    /// 统一契约：没有结果行的语句，参数是 sql.Value（布尔写成 t / f 走文本协议）
    pub fn execute(self: *Conn, text: []const u8, args: []const db.Value) !db.Exec {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        try self.wire.watch.begin();
        defer self.wire.watch.off();
        var res = try self.query_params(text, db.texts(arena.allocator(), args, bool_text));
        defer res.deinit();
        return .{ .affected = res.affected_rows() };
    }

    /// 统一契约：控制语句（BEGIN、SAVEPOINT、SET……）走文本协议
    pub fn command(self: *Conn, text: []const u8) !void {
        var r = try self.query(text);
        r.deinit();
    }

    /// 统一契约：有结果行的语句，给游标（流式：一行一行从连接上读）
    pub fn cursor(self: *Conn, text: []const u8, args: []const db.Value) !Cursor {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        try self.wire.watch.begin();
        errdefer self.wire.watch.off();
        return self.stream_params(text, db.texts(arena.allocator(), args, bool_text));
    }

    pub fn query(self: *Conn, sql: []const u8) !Result {
        self.wire.watch.off();
        self.w.query(sql);
        try self.flush();
        return self.collect();
    }

    /// 扩展查询协议、带参数（$1、$2…）：参数和结果都按文本传（text 格式，服务器按列类型转）；
    /// params 里 null 是 NULL。一条 Parse / Bind / Describe / Execute / Sync 流水线一次发出去。
    pub fn query_params(self: *Conn, sql: []const u8, params: []const ?[]const u8) !Result {
        const cached = try self.send_params(sql, params);
        const res = self.collect() catch |e| {
            if (cached) |i| self.forget(i); // 出错的语句不再信（Parse 没成、表结构变了、服务器重启过……）：下次重新 Parse
            return e;
        };
        return res;
    }

    /// 同 query_params，但不先收齐：给一个流，next() 一行一行从连接上读（大结果集不占内存）。
    /// 读完或 deinit 之前这个连接不能发别的查询；文本、字节的切片只到下一次 next 之前有效
    pub fn stream_params(self: *Conn, sql: []const u8, params: []const ?[]const u8) !Stream {
        const cached = try self.send_params(sql, params);
        return .{
            .conn = self,
            .cached = cached,
            .cells = List(?[]const u8).init(self.a),
            .kinds = List(db.Kind).init(self.a)
        };
    }

    // 发一条带参数的查询（Parse / Bind / Describe / Execute / Sync），回复留给调用的人读；给的是语句缓存里的下标（出错时要忘掉它）
    fn send_params(self: *Conn, sql: []const u8, params: []const ?[]const u8) !?usize {
        // 语句缓存：命中就只发 Bind（不再 Parse）；没命中先 Parse 成一个新名字的预备语句并记下
        var name: []const u8 = "";
        var cached: ?usize = null;
        var parsed = false;
        for n in self.to_close.items {
            self.w.close('S', n);
            mem.free(self.a, n);
        }
        self.to_close.clear();
        if (self.cache_max > 0) {
            self.cache_clock += 1;
            for e, i in self.cache.items, [0..) {
                if (e.sql == sql) {
                    cached = i;
                    break;
                }
            }
            if (cached == null) {
                if (self.cache.items.len >= self.cache_max) self.evict();
                self.cache_seq += 1;
                self.cache.push(.{
                    .sql = mem.dupe(self.a, u8, sql),
                    .name = fmt.alloc_print(self.a, $"s{self.cache_seq}"),
                    .used = self.cache_clock
                });
                cached = self.cache.items.len - 1;
                parsed = true;
            }
            const e = &self.cache.items[cached];
            e.used = self.cache_clock;
            name = e.name;
        }
        if (parsed or cached == null) self.w.parse(name, sql, &.{});
        const at = self.w.bind_begin("", name, &.{0}, params.len as u16);
        for p in params {
            if (p) |v| self.w.param(v) else self.w.param_null();
        }
        self.w.bind_end(at, 0);
        self.w.describe('P', "");
        self.w.execute("", 0);
        self.w.sync();
        try self.flush();
        return cached;
    }

    // 淘汰最久没用的一条：名字排进 to_close，下一条查询顺带 Close
    fn evict(self: *Conn) void {
        var oldest: usize = 0;
        for e, i in self.cache.items, [0..) {
            if (e.used < self.cache.items[oldest].used) oldest = i;
        }
        self.forget(oldest);
    }

    fn forget(self: *Conn, i: usize) void {
        const e = self.cache.swap_remove(i);
        mem.free(self.a, e.sql);
        self.to_close.push(e.name);
    }

    /// query_params 的方便写法：args 是元组，每个值按类型转成文本（整数、浮点、bool、文本 / 字节、?T）
    pub fn query_args(self: *Conn, sql: []const u8, args: $A) !Result {
        var texts = List(?[]const u8).init(self.a);
        defer {
            for t in texts.items { if (t) |v| mem.free(self.a, v); }
            texts.deinit();
        }
        for f in #fields(A) {
            texts.push(self.param_text(#field(args, f.name)));
        }
        return self.query_params(sql, texts.items);
    }

    // 一个参数的文本（拷一份，调用的人放）；null 是 NULL
    fn param_text(self: *Conn, v: $T) ?[]const u8 {
        if (#type_kind(T) == .optional) {
            if (v) |x| return self.param_text(x);
            return null;
        } else if (#type_kind(T) == .bool) {
            return mem.dupe(self.a, u8, if (v) "t" else "f");
        } else if (#type_kind(T) == .int or #type_kind(T) == .float) {
            return fmt.alloc_print(self.a, $"{v}");
        } else if ((comptime db.is_decimal(T)) or #has_method(T, "parse")) {
            return fmt.alloc_print(self.a, $"{v}"); // 十进制、Date / DateTime / Uuid：文本
        } else {
            return mem.dupe(self.a, u8, v);
        }
    }

    // 收一个查询的全部回复，直到 ReadyForQuery
    fn collect(self: *Conn) !Result {
        var res = Result{
            .a = self.a,
            .names = List([]const u8).init(self.a),
            .cells = List(?[]const u8).init(self.a),
            .kinds = List(db.Kind).init(self.a)
        };
        errdefer res.deinit();
        var failed = false;
        while (true) {
            const m = try self.read_message();
            if (m.kind == 'T') { // RowDescription
                var r = Reader{ .b = m.body };
                const n = try r.int16();
                res.ncols = n as usize;
                res.kinds.clear();
                for i in [0..n) {
                    _ = i;
                    const name = try r.cstr();
                    _ = try r.take(6); // 表 oid、列号
                    res.kinds.push(kind_of(try r.int32()));
                    _ = try r.take(8); // 长度、修饰、格式
                    res.names.push(mem.dupe(self.a, u8, name));
                }
            } else if (m.kind == 'D') { // DataRow
                var r = Reader{ .b = m.body };
                const n = try r.int16();
                for i in [0..n) {
                    const v = (try r.value()) ?? {
                        res.cells.push(null);
                        continue;
                    };
                    if (i < res.kinds.items.len and res.kinds.items[i] == .bytes) { // bytea：\x 十六进制解成字节
                        const out = mem.alloc(self.a, u8, bytea_len(v));
                        res.cells.push(bytea_decode(out, v) catch {
                            mem.free(self.a, out);
                            return error.bad_value;
                        });
                    } else {
                        res.cells.push(mem.dupe(self.a, u8, v));
                    }
                }
            } else if (m.kind == 'C') { // CommandComplete
                var r = Reader{ .b = m.body };
                if (res.tag.len != 0) mem.free(self.a, res.tag); // 多条语句：留最后一条的标签
                res.tag = mem.dupe(self.a, u8, try r.cstr());
            } else if (m.kind == 'E') {
                self.remember_error(m.body);
                failed = true;
            } else if (m.kind == 'G') { // COPY … FROM STDIN 走了 query：告诉服务器不发数据（不然它一直等），它回一个错
                self.copy_fail("COPY FROM STDIN goes through copy_in") catch {};
            } else if (m.kind == 'Z') {
                if (failed) try self.failed();
                return res;
            }
        }
    }

    /// COPY … FROM STDIN：服务器准备好收数据以后给一个写入器。write 写数据（COPY 的文本 / CSV 格式，自己按行拼，行尾 \n），
    /// finish 结束、给导入的行数；abort 让服务器丢掉这次导入。写完之前连接上不能发别的查询
    pub fn copy_in(self: *Conn, sql: []const u8) !CopyIn {
        self.w.query(sql);
        try self.flush();
        while (true) {
            const m = try self.read_message();
            switch (m.kind) {
                'G' => return .{ .conn = self },
                'E' => {
                    self.remember_error(m.body);
                    try self.until_ready();
                    try self.failed();
                },
                'Z' => return error.not_copy_in, // 不是 COPY … FROM STDIN
                else => {},
            }
        }
    }

    /// COPY … TO STDOUT：next() 一段一段读（服务器一般一行一段，文本 / CSV 格式），读完给 null；没读完 deinit 把剩下的读掉
    pub fn copy_out(self: *Conn, sql: []const u8) !CopyOut {
        self.w.query(sql);
        try self.flush();
        while (true) {
            const m = try self.read_message();
            switch (m.kind) {
                'H' => return .{ .conn = self },
                'E' => {
                    self.remember_error(m.body);
                    try self.until_ready();
                    try self.failed();
                },
                'Z' => return error.not_copy_out, // 不是 COPY … TO STDOUT
                else => {},
            }
        }
    }

    fn copy_fail(self: *Conn, reason: []const u8) !void {
        const at = self.w.begin('f');
        self.w.cstr(reason);
        self.w.end(at);
        try self.flush();
    }

    // COPY 收尾：读到 ReadyForQuery，给命令标签里的行数；中间有错报 server_error
    fn copy_result(self: *Conn) !u64 {
        var n: u64 = 0;
        var failed = false;
        while (true) {
            const m = try self.read_message();
            switch (m.kind) {
                'C' => {
                    var r = Reader{ .b = m.body };
                    n = tag_count(r.cstr() catch "");
                },
                'E' => {
                    self.remember_error(m.body);
                    failed = true;
                },
                'Z' => {
                    if (failed) try self.failed();
                    return n;
                },
                else => {},
            }
        }
    }

    // 读到 ReadyForQuery 为止（出错以后把这一轮的回复读完）
    fn until_ready(self: *Conn) !void {
        while ((try self.read_message()).kind != 'Z') {}
    }

    pub fn error_message(self: *const Conn) []const u8 {
        return self.last_message.items;
    }
};
