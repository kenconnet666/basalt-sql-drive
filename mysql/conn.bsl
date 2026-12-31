//*
MySQL / MariaDB 连接：TCP、握手 v10、认证（mysql_native_password、caching_sha2_password 的快速认证）、文本查询（COM_QUERY）。
caching_sha2_password 服务器缓存里没有这个用户时要完整认证：走 TLS 时直接发明文密码（加密的连接里），没有 TLS 时向服务器要 RSA 公钥、把（密码 + \0）和 nonce 异或后 OAEP（SHA-1）加密发回。

    var c = try Conn.connect(a, io.blocking(), io.Address.localhost(53306), .{ .user = "basalt", .password = "basalt", .database = "basalt" });
    defer c.close();
    var r = try c.query("select 1, 'x', null");
    defer r.deinit();
*//

import std.core.collections.{List};
import std.core.mem;
import std.io;
import std.tls;
import sql as db; // 统一抽象（契约、参数值、行解码）：本包里照旧叫 db
import std.core.fmt;
import std.core.time;
import std.diag;
import std.crypto.{RsaPublicKey, encrypt_oaep, Sha1};
import .protocol.{
    Writer, Reader, Packet, frame, parse_handshake, parse_ok, parse_err, native_password, caching_sha2_password
};
import .protocol.{
    server_more_results_exists, client_found_rows, client_long_password, client_protocol_41, client_transactions,
    client_secure_connection, client_multi_results, client_plugin_auth, client_connect_with_db, client_deprecate_eof
};

const client_plugin_auth_lenenc_client_data: u32 = 0x200000;

/// TLS：握手里服务器声明支持 SSL 就先发 SSLRequest 再握手（不支持是 error.tls_unsupported）。
/// host 是证书上的主机名；roots 不给用系统的根证书，自签的服务器给一个装了它证书的 RootStore.roots()。
/// 走 TLS 时 caching_sha2_password 的完整认证也能做（在加密的连接上直接发密码）
pub const TlsOptions = struct {
    host: []const u8,
    roots: ?*const tls.x509.Roots = null,
};

pub const Options = struct {
    user: []const u8,
    password: []const u8 = "",
    database: []const u8 = "",
    tls: ?TlsOptions = null,
    statement_cache: u32 = 64, // 带参数的查询缓存多少条预备语句（同样的 SQL 文本只 PREPARE 一次）；0 是不缓存（每次 PREPARE、用完 CLOSE）
    statement_timeout_ms: u32 = 0, // SELECT 最多跑多久（会话的 max_execution_time，超时报 3024；MySQL 只管只读的 SELECT）；0 是不限
};

// 缓存里的一条预备语句：SQL 文本是键，id 是服务器给的语句号
const Cached = struct { sql: []u8, id: u32, nparams: u16, used: u64 };

/// 文本结果：cells[行 * ncols + 列]，NULL 是 null
pub const Result = struct {
    a: mem.Allocator,
    ncols: usize = 0,
    names: List([]const u8),
    cells: List(?[]const u8),
    kinds: List(db.Kind), // 各列的类型
    affected_rows: u64 = 0,
    last_insert_id: u64 = 0,

    pub fn deinit(self: *Result) void {
        for n in self.names.items { mem.free(self.a, n); }
        for c in self.cells.items { if (c) |v| mem.free(self.a, v); }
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
        if (T != db.Value) return db.parse_text(T, cell);
        const k = i as usize;
        return db.value_in(if (k < self.res.kinds.items.len) self.res.kinds.items[k] else .text, cell);
    }
};

// 列定义里的类型号（enum_field_types）→ 哪一类。文字和二进制是同一批类型号，靠字符集分（63 是 binary）；TIME、JSON、BIT 当文字
fn kind_of(ty: u8, charset: u16) db.Kind {
    return switch (ty) {
        1, 2, 3, 8, 9, 13 => .int,
        4, 5 => .float,
        0, 246 => .decimal,
        10 => .date,
        11 => .time,
        7, 12 => .datetime,
        15, in [249..254] => if (charset == 63) .bytes else .text,
        else => .text,
    };
}

// 参数到这么大就走 COM_STMT_SEND_LONG_DATA，一块也是这么大
const long_data_min: usize = 1 << 20;

/// 流式的结果（Conn.stream_params；也是统一契约的结果游标 sql.Rows）：列定义在开头读好，next() 从连接上读下一个二进制行、
/// 值转成文本放在 cells 里（下一次 next 前有效）。读到 EOF / OK 是完；ERR 报 server_error。deinit 把没读完的读掉、
/// 没进缓存的语句关掉，连接回到能发下一条的状态
pub const Stream = struct {
    conn: *Conn,
    ex: Conn.Executed,
    types: List(u8),
    unsigned: List(bool),
    kinds: List(db.Kind), // 各列是哪一类：读成 sql.Value 用
    names: List(u8), // 列名，一个接一个、0 隔开
    cells: List(?[]const u8),
    ncols: usize = 0,
    affected: u64 = 0, // 没有结果集的语句：OK 包里的影响行数
    done: bool = false,

    fn read_header(self: *Stream) !void {
        const c = self.conn;
        const first = try c.read_packet();
        if (first.body.len == 0) return error.bad_packet;
        if (first.body[0] == 0xff) {
            c.remember_error(first.body);
            try self.conn.failed();
        }
        if (first.body[0] == 0x00) {
            const ok = try parse_ok(first.body);
            self.affected = ok.affected_rows;
            c.more = (ok.status & server_more_results_exists) != 0;
            try c.drain_more();
            try self.finish();
            return;
        }
        var r = Reader{ .b = first.body };
        self.ncols = ((try r.lenenc()) ?? return error.bad_packet) as usize;
        for i in [0..self.ncols) {
            _ = i;
            const cp = try c.read_packet();
            var cr = Reader{ .b = cp.body };
            for _ in [0..4) { _ = try cr.lenenc_str(); } // catalog、schema、table、org_table
            self.names.append_slice((try cr.lenenc_str()) ?? "");
            self.names.push(0);
            _ = try cr.lenenc_str(); // org_name
            _ = try cr.lenenc(); // 固定部分的长度
            const charset = try cr.int2();
            _ = try cr.int4(); // 列长
            const ty = try cr.int1();
            self.types.push(ty);
            self.kinds.push(kind_of(ty, charset));
            self.unsigned.push(((try cr.int2()) & 0x20) != 0);
        }
        if ((c.caps & client_deprecate_eof) == 0) _ = try c.read_packet();
    }

    fn clear_row(self: *Stream) void {
        for v in self.cells.items { if (v) |x| mem.free(self.conn.a, x); }
        self.cells.clear();
    }

    // 读完了：没进缓存的语句关掉
    fn finish(self: *Stream) !void {
        self.done = true;
        if (self.ex.hit == null) try self.conn.close_stmt(self.ex.stmt_id);
    }

    pub fn next(self: *Stream) !bool {
        const more = try self.next_row();
        const why = self.conn.wire.watch.why;
        if (why != null) { // 叫停了，它却正常结束（KILL 打断的 SLEEP 返回 1）：读完，照停了报
            while (!self.done) _ = try self.next_row();
        }
        if (self.done) self.conn.wire.watch.off();
        if (why) |e| return e;
        return more;
    }

    fn next_row(self: *Stream) !bool {
        if (self.done) return false;
        self.clear_row();
        const c = self.conn;
        const rp = try c.read_packet();
        if (rp.body.len == 0) return error.bad_packet;
        if (rp.body[0] == 0xff) {
            c.remember_error(rp.body);
            self.done = true;
            c.drop_failed(self.ex);
            try self.conn.failed();
        }
        if (rp.body[0] == 0xfe and rp.body.len < 0xffffff) {
            c.more = c.more_after(rp.body);
            try c.drain_more(); // CALL：后面的结果读掉
            try self.finish();
            return false;
        }
        // 二进制行：0x00、NULL 位图（(列数 + 7 + 2) / 8 个字节，从第 2 位起）、非 NULL 的值
        var rr = Reader{ .b = rp.body };
        _ = try rr.int1();
        const bm = try rr.take((self.ncols + 9) / 8);
        for i in [0..self.ncols) {
            const bit = i + 2;
            if ((bm[bit / 8] & ((1 << (bit % 8)) as u8)) != 0) {
                self.cells.push(null);
            } else {
                self.cells.push(try c.binary_value_text(&rr, self.types.items[i], self.unsigned.items[i]));
            }
        }
        return true;
    }

    pub fn column(self: *const Stream, T: type, i: i32) !T {
        const k = i as usize;
        const cell = if (k < self.cells.items.len) self.cells.items[k] else null;
        if (T == db.Value) return db.value_in(if (k < self.kinds.items.len) self.kinds.items[k] else .text, cell);
        return db.parse_text(T, cell);
    }

    /// 有几列
    pub fn column_count(self: *const Stream) usize {
        return self.kinds.items.len;
    }

    /// 第 i 列的名字（deinit 前有效）
    pub fn column_name(self: *const Stream, i: usize) []const u8 {
        var it = (self.names.items as []const u8).split("\0");
        var k: usize = 0;
        while (it.next()) |name| : (k += 1) { if (k == i) return name; }
        return "";
    }

    fn free_lists(self: *Stream) void {
        self.clear_row();
        self.cells.deinit();
        self.types.deinit();
        self.unsigned.deinit();
        self.kinds.deinit();
        self.names.deinit();
    }

    pub fn deinit(self: *Stream) void {
        while (!self.done) {
            _ = self.next() catch break;
        }
        self.free_lists();
    }
};

pub const Cursor = Stream;

const bool_text = db.BoolText{ .yes = "1", .no = "0", .plain_datetime = true };

/// Conn.cancel_token 给的：另开一条连接发一次 KILL QUERY
pub const CancelToken = struct {
    addr: io.Address,
    connection_id: u32,
    login: Options,

    pub fn cancel(self: CancelToken, a: mem.Allocator, stream_io: io.Io) !void {
        var k = try Conn.connect(a, stream_io, self.addr, self.login);
        defer k.close();
        const text = fmt.alloc_print(a, $"KILL QUERY {self.connection_id}");
        defer mem.free(a, text);
        var r = try k.query(text);
        r.deinit();
    }
};

pub const Conn = struct {
    // 统一契约（sql.Conn）：结果游标的类型；新行的主键看 Exec.last_insert_id（LAST_INSERT_ID）
    pub const Rows = Cursor;
    pub const returning = false;

    a: mem.Allocator,
    wire: *db.Wire(CancelToken), // 套接字的收发（放在堆上：Conn 是按值传的，TLS 连接里存着它的指针）
    // TLS 升级以后，包在 wire 外面
    secure: ?*tls.Conn = null,
    w: Writer,
    rbuf: List(u8),
    consumed: usize = 0,
    seq: u8 = 0,
    caps: u32 = 0,
    more: bool = false, // 刚读完的结果后面还有结果（结束包的 SERVER_MORE_RESULTS_EXISTS）
    // 取消用（cancel_token）：连的地址、服务器给的连接号、登录信息的一份拷贝（KILL QUERY 要另开一条连接登录）
    addr: io.Address,
    connection_id: u32 = 0,
    login: Options = .{ .user = "" },
    owns_login: bool = false, // login 里的字符串是拷过的（握手成功以后），close 时放
    // 最近一次 ERR 包：错误码、SQLSTATE、说明
    last_code: u16 = 0,
    last_state: [5]u8 = undefined,
    last_message: List(u8),
    cache: List(Cached),
    cache_max: usize = 0,
    cache_clock: u64 = 0,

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
            .cache_max = opts.statement_cache as usize
        };
        errdefer c.close();
        try c.handshake(opts);
        if (opts.statement_timeout_ms > 0) {
            const text = fmt.alloc_print(a, $"SET SESSION max_execution_time = {opts.statement_timeout_ms}");
            defer mem.free(a, text);
            var r = try c.query(text);
            r.deinit();
        }
        c.login = .{
            .user = mem.dupe(a, u8, opts.user),
            .password = mem.dupe(a, u8, opts.password),
            .database = mem.dupe(a, u8, opts.database),
            .statement_cache = 0
        };
        if (opts.tls) |t| c.login.tls = .{ .host = mem.dupe(a, u8, t.host), .roots = t.roots };
        c.owns_login = true;
        c.wire.token = c.cancel_token();
        return c;
    }

    /// 取消这个连接上正在跑的查询用的令牌：值拷贝，可以交给别的线程。MySQL 没有协议层的取消：令牌另开一条连接、用同样的登录信息发 `KILL QUERY 连接号`
    /// （同 go-sql-driver、mysql_async）。被取消的语句报错 1317（query execution was interrupted），`SLEEP()` 这类提前返回；令牌只在 Conn 关掉之前能用
    pub fn cancel_token(self: *const Conn) CancelToken {
        return .{ .addr = self.addr, .connection_id = self.connection_id, .login = self.login };
    }

    pub fn close(self: *Conn) void {
        if (self.owns_login) {
            mem.free(self.a, self.login.user);
            mem.free(self.a, self.login.password);
            mem.free(self.a, self.login.database);
            if (self.login.tls) |t| mem.free(self.a, t.host);
        }
        for e in self.cache.items { mem.free(self.a, e.sql); }
        self.cache.deinit(); // 服务器随连接关闭放掉这些语句，不用逐个 CLOSE
        self.w.clear();
        self.w.com_quit();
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
    // （last_code 是 MySQL 的错误编号）。服务器的说明附在错误上
    fn failed(self: *Conn) !noreturn {
        errdefer diag.error_about(self.error_message());
        const why = self.wire.watch.why;
        self.wire.watch.off();
        if (why) |e| return e;
        return switch (self.last_code) {
            1062, 1586 => error.unique_violation,
            1216, 1217, 1451, 1452 => error.foreign_key_violation,
            1048, 1364 => error.not_null_violation, // 1364：没给值、列也没有默认值
            3819 => error.check_violation,
            1213 => error.deadlock,
            1205 => error.lock_timeout,
            else => error.server_error,
        };
    }

    /// 统一契约：之后的 execute / cursor 最多跑多久、看着哪个 Canceler（sql 包的 wire.bsl）
    pub fn set_limit(self: *Conn, l: db.Limit) void {
        self.wire.watch.limit = l;
    }

    /// 读一个包（内容在下一次读之前有效）；记下它的序号
    fn read_packet(self: *Conn) !Packet {
        if (self.consumed != 0) {
            const rest = self.rbuf.items.len - self.consumed;
            for i in [0..rest) { self.rbuf.items[i] = self.rbuf.items[self.consumed + i]; }
            self.rbuf.items = self.rbuf.items[0..rest];
            self.consumed = 0;
        }
        while (true) {
            var used: usize = 0;
            if (frame(self.rbuf.items, &used)) |p| {
                self.consumed = used;
                self.seq = p.seq +% 1;
                return p;
            }
            var tmp: [8192]u8 = undefined;
            const n = self.fill(&tmp) catch |e| return self.wire.watch.why ?? e; // TLS 那层只报 read_failed
            if (n == 0) return error.connection_closed;
            self.rbuf.append_slice(tmp[0..n]);
        }
    }

    fn remember_error(self: *Conn, body: []const u8) void {
        const e = parse_err(body) catch return;
        self.last_code = e.code;
        for i in [0..5) { self.last_state[i] = if (i < e.state.len) e.state[i] else '0'; }
        self.last_message.items = self.last_message.items[0..0];
        self.last_message.append_slice(e.message);
    }

    fn handshake(self: *Conn, opts: Options) !void {
        const first = try self.read_packet();
        if (first.body.len != 0 and first.body[0] == 0xff) {
            self.remember_error(first.body);
            try self.failed();
        }
        const h = try parse_handshake(first.body);
        self.connection_id = h.connection_id;
        var caps: u32 = client_long_password
            | client_found_rows
            | client_protocol_41
            | client_transactions
            | client_secure_connection
            | client_multi_results
            | client_plugin_auth
            | client_plugin_auth_lenenc_client_data;
        if (opts.database.len != 0) caps |= client_connect_with_db;
        if (opts.tls != null) caps |= client_ssl;
        caps &= h.capabilities | client_connect_with_db;
        self.caps = caps;
        var seq = first.seq +% 1;
        if (opts.tls) |t| {
            // SSLRequest（HandshakeResponse 的前 32 字节：能力、最大包、字符集、23 个 0，序号 1），然后在套接字外面握手，真正的响应序号 2
            if (caps & client_ssl == 0) return error.tls_unsupported;
            self.w.clear();
            const req = self.w.begin(seq);
            self.w.int4(caps);
            self.w.int4(0x0100_0000);
            self.w.int1(connection_collation(h.charset));
            self.w.zeros(23);
            self.w.end(req);
            try self.flush();
            try self.upgrade_tls(t);
            seq +%= 1;
        }
        const plugin: []const u8 = if (h.auth_plugin.len != 0) h.auth_plugin else "mysql_native_password";
        var nonce = h.nonce;
        var tok20: [20]u8 = undefined;
        var tok32: [32]u8 = undefined;
        const token = self.token_for(plugin, opts.password, &nonce, &tok20, &tok32) ?? return error.unsupported_auth;
        // HandshakeResponse41（序号 1）
        self.w.clear();
        const at = self.w.begin(seq);
        self.w.int4(caps);
        self.w.int4(0x0100_0000); // max packet：16M
        self.w.int1(connection_collation(h.charset));
        self.w.zeros(23);
        self.w.cstr(opts.user);
        self.w.lenenc(token.len as u64);
        self.w.raw(token);
        if (opts.database.len != 0) self.w.cstr(opts.database);
        self.w.cstr(plugin);
        self.w.end(at);
        try self.flush();
        try self.finish_auth(opts, &nonce, plugin);
    }

    fn upgrade_tls(self: *Conn, t: TlsOptions) !void {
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

    // caching_sha2 的完整认证（没有 TLS）：把 (密码 + \0) 逐字节和 nonce 循环异或，用服务器的 RSA 公钥（PEM）做 OAEP（SHA-1）加密，发回去
    fn send_encrypted_password(self: *Conn, seq: u8, pem: []const u8, password: []const u8, nonce: []const u8) !void {
        const pk = RsaPublicKey.from_pem(pem) catch return error.bad_packet;
        if (password.len + 1 > 200 or nonce.len == 0) return error.bad_packet;
        var clear: [200]u8 = undefined;
        for i in [0 .. password.len + 1) {
            const b: u8 = if (i < password.len) password[i] else 0;
            clear[i] = b ^ nonce[i % nonce.len];
        }
        var out: [512]u8 = undefined;
        const ct = encrypt_oaep(Sha1, &out, clear[0 .. password.len + 1], &pk) catch return error.bad_packet;
        self.w.clear();
        const at = self.w.begin(seq);
        self.w.raw(ct);
        self.w.end(at);
        try self.flush();
    }

    fn token_for(
        self: *Conn, plugin: []const u8, password: []const u8, nonce: []const u8, t20: *[20]u8, t32: *[32]u8
    ) ?[]const u8 {
        _ = self;
        if (plugin == "mysql_native_password") return native_password(t20, password, nonce);
        if (plugin == "caching_sha2_password") return caching_sha2_password(t32, password, nonce);
        return null;
    }

    // 认证的往返：OK 就完了；AuthSwitchRequest（0xfe）换插件；AuthMoreData（0x01）是 caching_sha2 的快速认证结果
    fn finish_auth(self: *Conn, opts: Options, nonce0: *[20]u8, plugin0: []const u8) !void {
        var plugin = plugin0;
        var nonce: []const u8 = nonce0[0..];
        var awaiting_key = false; // 没有 TLS 的完整认证：已经向服务器要了 RSA 公钥，等它回
        while (true) {
            const p = try self.read_packet();
            if (p.body.len == 0) return error.bad_packet;
            const h = p.body[0];
            if (h == 0x00) return; // OK
            if (h == 0xff) {
                self.remember_error(p.body);
                try self.failed();
            }
            if (h == 0xfe) { // AuthSwitchRequest：插件名\0 + 新的 nonce（末尾有个 0）
                var r = Reader{ .b = p.body };
                _ = try r.int1();
                plugin = try r.cstr();
                var d = r.rest();
                if (d.len != 0 and d[d.len - 1] == 0) d = d[0 .. d.len - 1];
                nonce = d;
                var t20: [20]u8 = undefined;
                var t32: [32]u8 = undefined;
                const token = self.token_for(plugin, opts.password, nonce, &t20, &t32) ?? return error.unsupported_auth;
                self.w.clear();
                const at = self.w.begin(p.seq +% 1);
                self.w.raw(token);
                self.w.end(at);
                try self.flush();
            } else if (h == 0x01) { // AuthMoreData：0x03 快速认证成功（后面还有一个 OK），0x04 要完整认证，PEM 是服务器给的公钥
                if (awaiting_key) { // 公钥来了：(密码 + \0) 和 nonce 循环异或，RSA-OAEP（SHA-1）加密发回去
                    try self.send_encrypted_password(p.seq +% 1, p.body[1..], opts.password, nonce);
                    awaiting_key = false;
                    continue;
                }
                if (p.body.len >= 2 and p.body[1] == 0x03) continue;
                self.w.clear();
                if (self.secure == null) {
                    // 没有 TLS：要服务器的 RSA 公钥（一个字节 0x02），下一个包就是 PEM
                    const rq = self.w.begin(p.seq +% 1);
                    self.w.int1(0x02);
                    self.w.end(rq);
                    awaiting_key = true;
                } else {
                    // 加密的连接上直接发明文密码（\0 结尾）
                    const pw = self.w.begin(p.seq +% 1);
                    self.w.cstr(opts.password);
                    self.w.end(pw);
                }
                try self.flush();
            } else {
                return error.bad_packet;
            }
        }
    }

    /// 连接还活着没有（COM_PING，服务器回 OK）：池在借出前、空闲久了以后用它查；断了的是读写的错误（error.connection_reset 这类）
    pub fn ping(self: *Conn) !void {
        self.w.clear();
        self.w.com_ping();
        try self.flush();
        const p = try self.read_packet();
        if (p.body.len == 0) return error.bad_packet;
        if (p.body[0] == 0xff) {
            self.remember_error(p.body);
            try self.failed();
        }
        if (p.body[0] != 0x00) return error.bad_packet;
    }

    /// 统一契约：没有结果行的语句，参数是 sql.Value（按预备语句送，布尔写成 1 / 0）
    pub fn execute(self: *Conn, text: []const u8, args: []const db.Value) !db.Exec {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        try self.wire.watch.begin();
        defer self.wire.watch.off();
        var res = try self.query_params(text, db.texts(arena.allocator(), args, bool_text));
        defer res.deinit();
        return .{ .affected = res.affected_rows, .last_insert_id = res.last_insert_id as i64 };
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

    /// 文本查询（COM_QUERY）
    /// 文本协议的查询。服务器回了好几个结果（CALL 存储过程）时给第一个、后面的读掉（要全部的用 query_all）
    pub fn query(self: *Conn, sql: []const u8) !Result {
        self.wire.watch.off();
        self.w.clear();
        self.w.com_query(sql);
        try self.flush();
        var res = try self.read_text_result();
        errdefer res.deinit();
        try self.drain_more();
        return res;
    }

    /// 同 query，但每个结果都要：CALL 存储过程的各个结果集、最后的 OK 都在里面（按顺序；用完各自 deinit 再 deinit 列表）
    pub fn query_all(self: *Conn, sql: []const u8) !List(Result) {
        self.wire.watch.off();
        self.w.clear();
        self.w.com_query(sql);
        try self.flush();
        var out = List(Result).init(self.a);
        errdefer {
            for *r in out.items { r.deinit(); }
            out.deinit();
        }
        while (true) {
            out.push(try self.read_text_result());
            if (!self.more) return out;
        }
    }

    // 读一个文本结果（OK，或者列定义加行），结束包里记下后面还有没有结果（self.more）
    fn read_text_result(self: *Conn) !Result {
        self.more = false;
        var res = Result{
            .a = self.a,
            .names = List([]const u8).init(self.a),
            .cells = List(?[]const u8).init(self.a),
            .kinds = List(db.Kind).init(self.a)
        };
        errdefer res.deinit();
        const first = try self.read_packet();
        if (first.body.len == 0) return error.bad_packet;
        if (first.body[0] == 0xff) {
            self.remember_error(first.body);
            try self.failed();
        }
        if (first.body[0] == 0x00) { // OK：没有结果集
            const ok = try parse_ok(first.body);
            res.affected_rows = ok.affected_rows;
            res.last_insert_id = ok.last_insert_id;
            self.more = (ok.status & server_more_results_exists) != 0;
            return res;
        }
        var r = Reader{ .b = first.body };
        const ncols = ((try r.lenenc()) ?? return error.bad_packet) as usize;
        res.ncols = ncols;
        // 列定义：每列一个包（catalog、schema、table、org_table、name、org_name 都是 lenenc 字符串，后面一块固定的）
        for i in [0..ncols) {
            _ = i;
            const cp = try self.read_packet();
            var cr = Reader{ .b = cp.body };
            _ = try cr.lenenc_str(); // catalog
            _ = try cr.lenenc_str(); // schema
            _ = try cr.lenenc_str(); // table
            _ = try cr.lenenc_str(); // org_table
            const name = (try cr.lenenc_str()) ?? "";
            res.names.push(mem.dupe(self.a, u8, name));
            _ = try cr.lenenc_str(); // org_name
            _ = try cr.lenenc(); // 固定部分的长度
            const charset = try cr.int2();
            _ = try cr.int4(); // 列长
            res.kinds.push(kind_of(try cr.int1(), charset));
        }
        if ((self.caps & client_deprecate_eof) == 0) _ = try self.read_packet(); // 列后的 EOF
        // 行：每行一个包，每个值是 lenenc 字符串（NULL 是 0xfb）；0xfe 开头的短包是结束（EOF / OK）
        while (true) {
            const rp = try self.read_packet();
            if (rp.body.len == 0) return error.bad_packet;
            if (rp.body[0] == 0xff) {
                self.remember_error(rp.body);
                try self.failed();
            }
            if (rp.body[0] == 0xfe and rp.body.len < 0xffffff) {
                self.more = self.more_after(rp.body);
                return res;
            }
            var rr = Reader{ .b = rp.body };
            for i in [0..ncols) {
                _ = i;
                if (try rr.lenenc_str()) |v| res.cells.push(mem.dupe(self.a, u8, v)) else res.cells.push(null);
            }
        }
    }

    /// 带参数的查询：COM_STMT_PREPARE / EXECUTE / CLOSE（二进制协议）；参数按文本送（类型 var_string，服务器转），null 是 NULL；
    /// 结果的二进制值转成文本放进 Result（整数、浮点、日期时间、字符串……），所以和 query 一样用 get / decode 读
    pub fn query_params(self: *Conn, sql: []const u8, params: []const ?[]const u8) !Result {
        const ex = try self.send_execute(sql, params);
        var res = self.read_binary_result() catch |e| {
            self.drop_failed(ex);
            return e;
        };
        errdefer res.deinit();
        try self.drain_more(); // CALL：后面的结果读掉
        if (ex.hit == null) try self.close_stmt(ex.stmt_id); // 没进缓存的用完就关
        return res;
    }

    /// 同 query_params，但不先收齐：给一个流，next() 一行一行从连接上读（大结果集不占内存）。
    /// 读完或 deinit 之前这个连接不能发别的查询；当前行的值到下一次 next 前有效
    pub fn stream_params(self: *Conn, sql: []const u8, params: []const ?[]const u8) !Stream {
        const ex = try self.send_execute(sql, params);
        var st = Stream{
            .conn = self,
            .ex = ex,
            .types = List(u8).init(self.a),
            .unsigned = List(bool).init(self.a),
            .kinds = List(db.Kind).init(self.a),
            .names = List(u8).init(self.a),
            .cells = List(?[]const u8).init(self.a)
        };
        errdefer st.free_lists();
        st.read_header() catch |e| {
            self.drop_failed(ex);
            return e;
        };
        return st;
    }

    // 结束包（EOF，或者 DEPRECATE_EOF 时 0xfe 开头的 OK）里的状态：后面还有没有结果
    fn more_after(self: *const Conn, body: []const u8) bool {
        var status: u16 = 0;
        if ((self.caps & client_deprecate_eof) != 0) {
            status = (parse_ok(body) catch return false).status;
        } else if (body.len >= 5) { // EOF：0xfe、警告数、状态
            status = (body[3] as u16) | ((body[4] as u16) << 8);
        }
        return (status & server_more_results_exists) != 0;
    }

    // 后面还有结果（self.more）：一个个读掉（文本、二进制的行都不解析，只跳过）；中间的错报出来
    fn drain_more(self: *Conn) !void {
        while (self.more) {
            self.more = false;
            const first = try self.read_packet();
            if (first.body.len == 0) return error.bad_packet;
            if (first.body[0] == 0xff) {
                self.remember_error(first.body);
                try self.failed();
            }
            if (first.body[0] == 0x00) {
                self.more = ((try parse_ok(first.body)).status & server_more_results_exists) != 0;
                continue;
            }
            var r = Reader{ .b = first.body };
            const ncols = ((try r.lenenc()) ?? return error.bad_packet) as usize;
            for i in [0..ncols) {
                _ = i;
                _ = try self.read_packet();
            }
            if ((self.caps & client_deprecate_eof) == 0) _ = try self.read_packet();
            while (true) {
                const rp = try self.read_packet();
                if (rp.body.len == 0) return error.bad_packet;
                if (rp.body[0] == 0xff) {
                    self.remember_error(rp.body);
                    try self.failed();
                }
                if (rp.body[0] == 0xfe and rp.body.len < 0xffffff) {
                    self.more = self.more_after(rp.body);
                    break;
                }
            }
        }
    }

    // 出错的语句不再信：下次重新 PREPARE（没进缓存的直接关）
    fn drop_failed(self: *Conn, ex: Executed) void {
        if (ex.hit) |i| self.forget(i) else self.close_stmt(ex.stmt_id) catch {};
    }

    // COM_STMT_EXECUTE 发出去（语句缓存：命中直接 EXECUTE；没命中 PREPARE 一次、把语句号记下，缓存关着的用完 CLOSE），回复留给调用的人读
    fn send_execute(self: *Conn, sql: []const u8, params: []const ?[]const u8) !Executed {
        var hit: ?usize = null;
        if (self.cache_max > 0) {
            self.cache_clock += 1;
            for e, i in self.cache.items, [0..) {
                if (e.sql == sql) {
                    hit = i;
                    break;
                }
            }
        }
        var stmt_id: u32 = 0;
        var nparams: u16 = 0;
        if (hit) |i| {
            self.cache.items[i].used = self.cache_clock;
            stmt_id = self.cache.items[i].id;
            nparams = self.cache.items[i].nparams;
            if (nparams as usize != params.len) return error.param_count_mismatch;
        } else {
            const pr = try self.prepare(sql);
            stmt_id = pr.id;
            nparams = pr.nparams;
            if (nparams as usize != params.len) {
                try self.close_stmt(stmt_id);
                return error.param_count_mismatch;
            }
            if (self.cache_max > 0) {
                if (self.cache.items.len >= self.cache_max) try self.evict();
                self.cache.push(.{
                    .sql = mem.dupe(self.a, u8, sql),
                    .id = stmt_id,
                    .nparams = nparams,
                    .used = self.cache_clock
                });
                hit = self.cache.items.len - 1;
            }
        }
        // 大的参数先用 COM_STMT_SEND_LONG_DATA 一块块送（服务器不回包、在它那里拼好）：一个包最多 16 MiB，
        // EXECUTE 也不用把整块拷进去；EXECUTE 里这些参数只写类型、不写值
        for p, i in params, [0..) {
            const v = p ?? continue;
            if (v.len < long_data_min) continue;
            var off: usize = 0;
            while (off < v.len) {
                const n = #min(v.len - off, long_data_min);
                self.w.clear();
                const lat = self.w.begin(0);
                self.w.int1(0x18);
                self.w.int4(stmt_id);
                self.w.int2(i as u16);
                self.w.raw(v[off .. off + n]);
                self.w.end(lat);
                try self.flush();
                off += n;
            }
        }
        // COM_STMT_EXECUTE
        self.w.clear();
        const at = self.w.begin(0);
        self.w.int1(0x17);
        self.w.int4(stmt_id);
        self.w.int1(0); // 不用游标
        self.w.int4(1); // 迭代次数
        if (nparams != 0) {
            var bitmap = List(u8).init(self.a);
            defer bitmap.deinit();
            var k: usize = 0;
            while (k < (params.len + 7) / 8) : (k += 1) { bitmap.push(0); }
            for p, i in params, [0..) {
                if (p == null) bitmap.items[i / 8] |= (1 << (i % 8)) as u8;
            }
            self.w.raw(bitmap.items);
            self.w.int1(1); // 新的参数类型跟在后面
            for p in params { _ = p; self.w.int2(0x00fd); } // var_string，有符号
            for p in params {
                if (p) |v| {
                    if (v.len >= long_data_min) continue; // 送过了
                    self.w.lenenc(v.len as u64);
                    self.w.raw(v);
                }
            }
        }
        self.w.end(at);
        try self.flush();
        return .{ .hit = hit, .stmt_id = stmt_id };
    }

    const Executed = struct { hit: ?usize, stmt_id: u32 };

    const Prepared = struct { id: u32, nparams: u16 };

    // COM_STMT_PREPARE：读回语句号和参数个数（参数、列的定义包读掉）
    fn prepare(self: *Conn, sql: []const u8) !Prepared {
        self.w.clear();
        self.w.com_stmt_prepare(sql);
        try self.flush();
        const pp = try self.read_packet();
        if (pp.body.len == 0) return error.bad_packet;
        if (pp.body[0] == 0xff) {
            self.remember_error(pp.body);
            try self.failed();
        }
        var pr = Reader{ .b = pp.body };
        _ = try pr.int1();
        const id = try pr.int4();
        const ncols = try pr.int2();
        const nparams = try pr.int2();
        // 参数定义、列定义各一串包（后面各跟一个 EOF）；这里只读掉
        if (nparams != 0) {
            var k: u16 = 0;
            while (k < nparams) : (k += 1) { _ = try self.read_packet(); }
            if ((self.caps & client_deprecate_eof) == 0) _ = try self.read_packet();
        }
        if (ncols != 0) {
            var k: u16 = 0;
            while (k < ncols) : (k += 1) { _ = try self.read_packet(); }
            if ((self.caps & client_deprecate_eof) == 0) _ = try self.read_packet();
        }
        return .{ .id = id, .nparams = nparams };
    }

    // 淘汰最久没用的一条（COM_STMT_CLOSE）
    fn evict(self: *Conn) !void {
        var oldest: usize = 0;
        for e, i in self.cache.items, [0..) {
            if (e.used < self.cache.items[oldest].used) oldest = i;
        }
        const id = self.cache.items[oldest].id;
        const e = self.cache.swap_remove(oldest);
        mem.free(self.a, e.sql);
        try self.close_stmt(id);
    }

    fn forget(self: *Conn, i: usize) void {
        const id = self.cache.items[i].id;
        const e = self.cache.swap_remove(i);
        mem.free(self.a, e.sql);
        self.close_stmt(id) catch {};
    }

    /// query_params 的方便写法：args 是元组，每个值按类型转成文本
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

    fn param_text(self: *Conn, v: $T) ?[]const u8 {
        if (#type_kind(T) == .optional) {
            if (v) |x| return self.param_text(x);
            return null;
        } else if (#type_kind(T) == .bool) {
            return mem.dupe(self.a, u8, if (v) "1" else "0");
        } else if (#type_kind(T) == .int or #type_kind(T) == .float) {
            return fmt.alloc_print(self.a, $"{v}");
        } else if (T == time.DateTime) {
            return db.plain_utc(self.a, v); // DATETIME 不认 Z、偏移：写成 UTC
        } else if ((comptime db.is_decimal(T)) or #has_method(T, "parse")) {
            return fmt.alloc_print(self.a, $"{v}"); // 十进制、Date / DateTime / Uuid：文本
        } else {
            return mem.dupe(self.a, u8, v);
        }
    }

    fn show(self: *Conn, v: $T) []const u8 {
        return fmt.alloc_print(self.a, $"{v}");
    }

    fn close_stmt(self: *Conn, id: u32) !void {
        self.w.clear();
        self.w.com_stmt_close(id); // 服务器不回包
        try self.flush();
    }

    // COM_STMT_EXECUTE 的回复：OK、ERR 或者 列数 + 列定义 + 二进制行
    fn read_binary_result(self: *Conn) !Result {
        self.more = false;
        var res = Result{
            .a = self.a,
            .names = List([]const u8).init(self.a),
            .cells = List(?[]const u8).init(self.a),
            .kinds = List(db.Kind).init(self.a)
        };
        errdefer res.deinit();
        const first = try self.read_packet();
        if (first.body.len == 0) return error.bad_packet;
        if (first.body[0] == 0xff) {
            self.remember_error(first.body);
            try self.failed();
        }
        if (first.body[0] == 0x00) {
            const ok = try parse_ok(first.body);
            res.affected_rows = ok.affected_rows;
            res.last_insert_id = ok.last_insert_id;
            self.more = (ok.status & server_more_results_exists) != 0;
            return res;
        }
        var r = Reader{ .b = first.body };
        const ncols = ((try r.lenenc()) ?? return error.bad_packet) as usize;
        res.ncols = ncols;
        var types = List(u8).init(self.a);
        defer types.deinit();
        var unsigned = List(bool).init(self.a);
        defer unsigned.deinit();
        for i in [0..ncols) {
            _ = i;
            const cp = try self.read_packet();
            var cr = Reader{ .b = cp.body };
            _ = try cr.lenenc_str();
            _ = try cr.lenenc_str();
            _ = try cr.lenenc_str();
            _ = try cr.lenenc_str();
            const name = (try cr.lenenc_str()) ?? "";
            _ = try cr.lenenc_str(); // org_name
            _ = try cr.lenenc(); // 固定部分的长度（0x0c）
            const charset = try cr.int2();
            _ = try cr.int4(); // 列长
            const ty = try cr.int1();
            types.push(ty);
            res.kinds.push(kind_of(ty, charset));
            const flags = try cr.int2();
            unsigned.push((flags & 0x20) != 0);
            res.names.push(mem.dupe(self.a, u8, name));
        }
        if ((self.caps & client_deprecate_eof) == 0) _ = try self.read_packet();
        while (true) {
            const rp = try self.read_packet();
            if (rp.body.len == 0) return error.bad_packet;
            if (rp.body[0] == 0xff) {
                self.remember_error(rp.body);
                try self.failed();
            }
            if (rp.body[0] == 0xfe and rp.body.len < 0xffffff) {
                self.more = self.more_after(rp.body);
                return res;
            }
            // 二进制行：0x00、NULL 位图（(列数 + 7 + 2) / 8 个字节，从第 2 位起）、非 NULL 的值
            var rr = Reader{ .b = rp.body };
            _ = try rr.int1();
            const bm = try rr.take((ncols + 9) / 8);
            for i in [0..ncols) {
                const bit = i + 2;
                if ((bm[bit / 8] & ((1 << (bit % 8)) as u8)) != 0) {
                    res.cells.push(null);
                } else {
                    res.cells.push(try self.binary_value_text(&rr, types.items[i], unsigned.items[i]));
                }
            }
        }
    }

    // 一个二进制值转成文本（拷一份）
    fn binary_value_text(self: *Conn, r: *Reader, ty: u8, uns: bool) !?[]const u8 {
        if (ty == 1) { // tiny
            const v = try r.int1();
            return if (uns) self.show(v) else self.show(#bit_cast(i8, v)); // 有符号的按位解释（as 会查范围，负数会停下）
        } else if (ty == 2 or ty == 13) { // short、year
            const v = try r.int2();
            return if (uns) self.show(v) else self.show(#bit_cast(i16, v));
        } else if (ty == 3 or ty == 9) { // long、int24
            const v = try r.int4();
            return if (uns) self.show(v) else self.show(#bit_cast(i32, v));
        } else if (ty == 8) { // longlong
            const v = try r.int8();
            return if (uns) self.show(v) else self.show(#bit_cast(i64, v));
        } else if (ty == 4) { // float
            const bits = try r.int4();
            const f: f32 = #bit_cast(f32, bits);
            return fmt.alloc_print(self.a, $"{f}");
        } else if (ty == 5) { // double
            const bits = try r.int8();
            const f: f64 = #bit_cast(f64, bits);
            return fmt.alloc_print(self.a, $"{f}");
        } else if (ty == 10 or ty == 12 or ty == 7) { // date、datetime、timestamp：长度字节 + (年 月 日 [时 分 秒 [微秒]])
            const n = try r.int1();
            if (n == 0) return mem.dupe(self.a, u8, if (ty == 10) "0000-00-00" else "0000-00-00 00:00:00");
            const y = try r.int2();
            const mo = try r.int1();
            const d = try r.int1();
            if (ty == 10 or n == 4) return fmt.alloc_print(self.a, $"{y:04}-{mo:02}-{d:02}");
            const h = try r.int1();
            const mi = try r.int1();
            const se = try r.int1();
            if (n == 7) return fmt.alloc_print(self.a, $"{y:04}-{mo:02}-{d:02} {h:02}:{mi:02}:{se:02}");
            const us = try r.int4();
            return fmt.alloc_print(self.a, $"{y:04}-{mo:02}-{d:02} {h:02}:{mi:02}:{se:02}.{us:06}");
        } else if (ty == 11) { // time：长度字节 + (符号 天 时 分 秒 [微秒])
            const n = try r.int1();
            if (n == 0) return mem.dupe(self.a, u8, "00:00:00");
            const neg = try r.int1();
            const days = try r.int4();
            const h = try r.int1();
            const mi = try r.int1();
            const se = try r.int1();
            const hours = days * 24 + (h as u32);
            const sign: []const u8 = if (neg != 0) "-" else "";
            if (n == 8) return fmt.alloc_print(self.a, $"{sign}{hours:02}:{mi:02}:{se:02}");
            const us = try r.int4();
            return fmt.alloc_print(self.a, $"{sign}{hours:02}:{mi:02}:{se:02}.{us:06}");
        } else { // 别的（字符串、blob、decimal、json、enum、set、bit、geometry）都是 lenenc 字节串
            const v = (try r.lenenc_str()) ?? return null;
            return mem.dupe(self.a, u8, v);
        }
    }

    pub fn error_message(self: *const Conn) []const u8 {
        return self.last_message.items;
    }
};

// 连接的排序规则：服务器默认的是 utf8mb4 的哪一种就用哪一种。CAST(列 AS CHAR) 的结果带着连接的排序规则，
// 和默认建的列不一样时，两边一比较 MySQL 就报 Illegal mix of collations
fn connection_collation(server: u8) u8 {
    const is_utf8mb4 = server == 45 or server == 46 or server in [224..248) or server == 255;
    return if (is_utf8mb4) server else 45; // 45：utf8mb4_general_ci，各个版本和 MariaDB 都有
}
