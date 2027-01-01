//*
basalt-sqlite：直接调 C：官方 amalgamation 的 `sqlite3.c`（放 `vendor/`），用 basalt 的 clang 编、按内容缓存。
SQLite 的调用是阻塞的；一个连接同一时刻只给一个线程用（`SQLITE_THREADSAFE=2`）。

    var db = try sqlite.Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, name text, age integer)");
    var ins = try db.prepare("insert into t(name, age) values (?, ?)");
    defer ins.finalize();
    try ins.run(.{ "ada", @as(?i64, 36) });
    const Row = struct { name: []const u8, age: ?i64 };
    var q = try db.prepare("select name, age from t order by id");
    defer q.finalize();
    while (try q.next(Row)) |r| { … }    // 按位置解码：Row 的字段顺序就是 select 的列顺序

类型映射见 docs/design.md：整数 / 布尔 → INTEGER，浮点 → REAL，文本和字节 → TEXT / BLOB，`?T` → NULL。
文本和字节的切片只在下一次 `next()` / `reset()` / `finalize()` 之前有效。
*//

import c;
import std.core.c as cstr;
import std.core.mem;
import std.core.fmt;
import sql as db; // 统一抽象（契约、参数值、行解码）：本包里照旧叫 db
import std.core.decimal;
import std.core.time.{DateTime, Instant};
import std.diag;
import std.io;

pub import .tx.{Tx, Mode};
pub import .tx.begin as begin_tx;

// 出错时的 error：违反约束、锁的几种见 sql/conn.bsl 的契约；别的是 open_failed、prepare_failed、bind_failed、step_failed、exec_failed、
// type_mismatch（这一列的类型和 Row 的字段对不上）、out_of_range（值放不进目标类型）、out_of_memory

// 语句缓存：每个连接最多缓存这么多条 prepare 好的语句（按 SQL 文本找，满了淘汰最久没用的）
const cache_size = 32;

const Slot = struct {
    sql: ?[*:0]u8 = null, // SQL 文本的拷贝（c_allocator 里，后面跟着 0）
    len: usize = 0,
    st: ?*c.stmt = null,
    busy: bool = false, // 借出去了还没还
    used: u64 = 0, // 最近一次借的时刻（Db.clock）
};

/// 借来的语句（Db.lease）：用完调 done()。缓存里的还回去（重置、清掉绑定），不在缓存里的（同一条正被借着）直接 finalize
pub const Lease = struct {
    st: Stmt,
    slot: ?usize,

    pub fn stmt(self: *Lease) *Stmt {
        return &self.st;
    }

    pub fn done(self: *Lease) void {
        if (self.slot) |i| {
            self.st.reset();
            self.st.clear_bindings();
            self.st.db.slots[i].busy = false;
        } else {
            self.st.finalize();
        }
    }
};

/// 统一契约的结果游标（sql.Rows）：借来的语句一步步走（文本、字节的切片只到下一次 next 前有效）
pub const Cursor = struct {
    lease: Lease,

    pub fn next(self: *Cursor) !bool {
        return self.lease.stmt().step();
    }

    pub fn column(self: *Cursor, T: type, i: i32) !T {
        return self.lease.stmt().column(T, i);
    }

    pub fn column_count(self: *Cursor) usize {
        return self.lease.stmt().column_count();
    }

    pub fn column_name(self: *Cursor, i: usize) []const u8 {
        return self.lease.stmt().column_name(i);
    }

    pub fn deinit(self: *Cursor) void {
        self.lease.done();
        self.lease.st.db.unwatch();
    }
};

// sql.Value 按类型绑（日期、日期时间、UUID 是 ISO / 标准写法的文本）
fn bind_values(st: *Stmt, args: []const db.Value) !void {
    for v, i in args, [0..) {
        const at = (i + 1) as i32;
        switch (v) {
            .null_ => {
                const none: ?i64 = null;
                try st.bind(at, none);
            },
            .int => |x| try st.bind(at, x),
            .big => |x| { // 放不进 i64 的整数：十进制文本（补零到 78 位，文本次序就是数的次序；列没有类型亲和，原样存，读的时候按文本解析）
                var buf: [80]u8 = undefined;
                try st.bind(at, x.sortable_text(&buf));
            },
            .float => |x| try st.bind(at, x),
            .wide_float => |x| try st.bind(at, x),
            .text => |x| try st.bind(at, x),
            .bytes => |x| try st.bind_blob(at, x),
            .boolean => |x| try st.bind(at, x),
            .date => |x| try st.bind(at, x),
            .time => |x| try st.bind(at, x),
            .datetime => |x| try st.bind(at, x),
            .uuid => |x| try st.bind(at, x),
            .dec => |x| try st.bind(at, x),
            .many => return error.list_value, // 一串值只在 IN 里，ORM 渲染时展开了
        }
    }
}

// SQLite 每隔一段叫一次：非 0 就停下这条语句（SQLITE_INTERRUPT）
fn on_progress(p: ?*anyopaque) i32 {
    const w = p.! as *db.Watch;
    return if (w.due()) 1 else 0;
}

// 等别的连接放锁。SQLite 自带的 busy_timeout 是让线程睡：在事件循环里整个循环跟着停住，拿着锁的那个（同一个循环上的另一个
// 协程）没有机会提交，等满时限再报错。协程有自己的栈，在 SQLite 的回调里让出去就行（io.current()：不在循环里的照旧睡线程）
const LockWait = struct {
    limit_ms: u32,
    since: Instant = undefined,
    waiting: bool = false, // 正停在 SQLite 里面：这时别的协程不能碰这个连接
    canceled: bool = false,
};

fn on_busy(p: ?*anyopaque, count: i32) i32 {
    const w = p.! as *LockWait;
    if (count == 0) w.since = .now();
    const gone = w.since.elapsed().ms();
    if (gone >= w.limit_ms) return 0;
    w.waiting = true;
    defer w.waiting = false;
    const pause = #min(w.limit_ms - gone, if (count < 4) (1 as u64) << (count as u32) else 20);
    io.current().sleep(.from_ms(pause)) catch {
        w.canceled = true;
        return 0;
    };
    return 1;
}

pub const JournalMode = enum { default, wal, delete, memory };
pub const Synchronous = enum { default, off, normal, full };

/// 打开时的设置（参照 rusqlite / sqlx 的 SqliteConnectOptions）
pub const OpenOptions = struct {
    busy_timeout_ms: u32 = 5000, // 别的连接锁着库时等多久再报 busy（0 是马上报）
    foreign_keys: bool = false, // SQLite 的外键默认不查，要打开
    journal_mode: JournalMode = .default, // wal：读写互不挡（文件库推荐）
    synchronous: Synchronous = .default,
};

pub const Db = struct {
    handle: ?*c.sqlite3,
    slots: [cache_size]Slot = #zero([cache_size]Slot),
    clock: u64 = 0,
    watch: db.Watch = .{}, // 限时、取消（set_limit）
    lock_wait: *LockWait, // SQLite 拿着它的地址，Db 自己能挪

    /// 打开（没有这个文件就建）：path 是文件，":memory:" 是只在内存里的。选项不写时 busy_timeout（被别的连接锁住时等多久再报 busy）
    /// 是 5 秒，外键、journal_mode、synchronous 都是 SQLite 自己的默认
    @also_called("open_with", "connect", "init")
    pub fn open(path: []const u8, opts: OpenOptions = .{}) !Db {
        const z = cstr.dupe_z(mem.c_allocator(), path);
        defer cstr.free_z(mem.c_allocator(), z);
        var h: ?*c.sqlite3 = null;
        if (c.open(z.ptr, &h) != c.OK) {
            _ = c.close(h);
            return error.open_failed;
        }
        const w = mem.create(mem.c_allocator(), LockWait);
        w.* = .{ .limit_ms = opts.busy_timeout_ms };
        var conn = Db{ .handle = h, .lock_wait = w };
        errdefer conn.close();
        if (c.busy_handler(h, on_busy, w) != c.OK) return error.open_failed;
        if (opts.foreign_keys) try conn.exec("pragma foreign_keys = on");
        switch (opts.journal_mode) {
            .default => {},
            .wal => try conn.exec("pragma journal_mode = wal"),
            .delete => try conn.exec("pragma journal_mode = delete"),
            .memory => try conn.exec("pragma journal_mode = memory"),
        }
        switch (opts.synchronous) {
            .default => {},
            .off => try conn.exec("pragma synchronous = off"),
            .normal => try conn.exec("pragma synchronous = normal"),
            .full => try conn.exec("pragma synchronous = full"),
        }
        return conn;
    }

    pub fn close(self: *Db) void {
        for *sl in &self.slots {
            if (sl.st != null) _ = c.finalize(sl.st);
            if (sl.sql) |p| cstr.free_z(mem.c_allocator(), p[0..sl.len] as [:0]const u8);
            sl.* = .{};
        }
        _ = c.close(self.handle);
        if (self.handle != null) mem.destroy(mem.c_allocator(), self.lock_wait);
        self.handle = null;
    }

    /// 最近一次出错的文字（SQLite 自己的说明）
    pub fn error_message(self: *const Db) []const u8 {
        const m = c.errmsg(self.handle) ?? return "";
        return cstr.span(m);
    }

    // 语句失败了报什么：是我们叫停的报为什么停，违反约束、锁的几种分开报（sql/conn.bsl 的契约），别的是 other。SQLite 的说明附在错误上
    fn failed(self: *Db, other: anyerror) !noreturn {
        errdefer diag.error_about(self.error_message());
        const code = c.extended_errcode(self.handle);
        switch (code) {
            c.CONSTRAINT_UNIQUE, c.CONSTRAINT_PRIMARYKEY, c.CONSTRAINT_ROWID => return error.unique_violation,
            c.CONSTRAINT_FOREIGNKEY => return error.foreign_key_violation,
            c.CONSTRAINT_NOTNULL => return error.not_null_violation,
            c.CONSTRAINT_CHECK => return error.check_violation,
            c.BUSY_SNAPSHOT => return error.deadlock, // 读过的数据别人改了：等也没用，从头来
            else => {},
        }
        const kind = code & 0xff;
        if (kind == c.BUSY or kind == c.LOCKED) {
            const canceled = self.lock_wait.canceled;
            self.lock_wait.canceled = false;
            return if (canceled) error.canceled else error.lock_timeout;
        }
        if (kind == c.INTERRUPT) return self.watch.why ?? other;
        return other;
    }

    // 连接一次给一个协程用：另一个正停在这个连接里等锁时进来，SQLite 不许
    fn ready(self: *const Db) !void {
        if (self.lock_wait.waiting) return error.connection_busy;
    }

    /// 执行没有结果的语句（可以是用 ; 分开的几条）
    pub fn exec(self: *Db, sql: [:0]const u8) !void {
        try self.ready();
        if (c.exec(self.handle, sql.ptr, null, null, null) != c.OK) try self.failed(error.exec_failed);
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) !Stmt {
        try self.ready();
        var st: ?*c.stmt = null;
        if (c.prepare_v2(self.handle, sql.ptr, sql.len as i32, &st, null) != c.OK)
            try self.failed(error.prepare_failed);
        return .{ .handle = st, .db = self };
    }

    /// 借一条带缓存的语句：同样的 SQL 文本第二次起不用再 prepare（参数不进缓存的键，值是每次绑的）。借出去的在 done() 之前不会被淘汰；
    /// 同一条正被借着时再借，给一条不进缓存的新语句（done() 时 finalize）
    pub fn lease(self: *Db, sql: []const u8) !Lease {
        self.clock += 1;
        var victim: usize = cache_size; // 空槽，或者最久没用的不忙的槽
        var oldest: u64 = 0xffff_ffff_ffff_ffff;
        for i in [0..cache_size) {
            const sl = &self.slots[i];
            if (sl.sql) |p| {
                if (sl.len == sql.len and p[0..sl.len] == sql) {
                    if (sl.busy) return self.lease_uncached(sql);
                    sl.busy = true;
                    sl.used = self.clock;
                    return .{ .st = .{ .handle = sl.st, .db = self }, .slot = i };
                }
                if (!sl.busy and sl.used < oldest) {
                    oldest = sl.used;
                    victim = i;
                }
            } else if (victim == cache_size or oldest != 0) {
                victim = i; // 空槽优先
                oldest = 0;
            }
        }
        if (victim == cache_size) return self.lease_uncached(sql); // 全忙
        const copy = cstr.dupe_z(mem.c_allocator(), sql);
        var st: ?*c.stmt = null;
        if (c.prepare_v2(self.handle, copy.ptr, copy.len as i32, &st, null) != c.OK) {
            cstr.free_z(mem.c_allocator(), copy);
            try self.failed(error.prepare_failed);
        }
        const sl = &self.slots[victim];
        if (sl.st != null) _ = c.finalize(sl.st);
        if (sl.sql) |p| cstr.free_z(mem.c_allocator(), p[0..sl.len] as [:0]const u8);
        sl.* = .{ .sql = copy.ptr, .len = copy.len, .st = st, .busy = true, .used = self.clock };
        return .{ .st = .{ .handle = st, .db = self }, .slot = victim };
    }

    fn lease_uncached(self: *Db, sql: []const u8) !Lease {
        const copy = cstr.dupe_z(mem.c_allocator(), sql);
        defer cstr.free_z(mem.c_allocator(), copy);
        var st: ?*c.stmt = null;
        if (c.prepare_v2(self.handle, copy.ptr, copy.len as i32, &st, null) != c.OK)
            try self.failed(error.prepare_failed);
        return .{ .st = .{ .handle = st, .db = self }, .slot = null };
    }

    // 统一契约（sql.Conn）：结果游标的类型；新行的主键看 Exec.last_insert_id（rowid）
    pub const Rows = Cursor;
    pub const returning = false;

    /// 统一契约：没有结果行的语句（语句缓存里借，参数按类型绑）
    pub fn execute(self: *Db, text: []const u8, args: []const db.Value) !db.Exec {
        try self.start_watch();
        defer self.unwatch();
        var l = try self.lease(text);
        defer l.done();
        try bind_values(l.stmt(), args);
        _ = try l.stmt().step();
        return .{ .affected = self.changes() as u64, .last_insert_id = self.last_insert_rowid() };
    }

    /// 统一契约：控制语句（BEGIN、SAVEPOINT……）；SQLite 没有两种协议，同 execute
    pub fn command(self: *Db, text: []const u8) !void {
        var l = try self.lease(text);
        defer l.done();
        _ = try l.stmt().step();
    }

    /// 统一契约：之后的 execute / cursor 最多跑多久、看着哪个 Canceler（sql 包的 wire.bsl）。跑语句的线程每走 1000 步虚拟机指令看一次；
    /// 等别的连接放锁的时候不看（那段归 busy_timeout_ms 管）。同时开着几个游标时，关掉一个以后剩下的不再限时
    pub fn set_limit(self: *Db, l: db.Limit) void {
        self.watch.limit = l;
    }

    fn start_watch(self: *Db) !void {
        try self.watch.begin();
        if (self.watch.active) c.progress_handler(self.handle, 1000, on_progress, &self.watch);
    }

    fn unwatch(self: *Db) void {
        if (self.watch.active) c.progress_handler(self.handle, 0, null, null);
        self.watch.off();
    }

    /// 统一契约：有结果行的语句，给游标（用完 deinit 把语句还给缓存）
    pub fn cursor(self: *Db, text: []const u8, args: []const db.Value) !Cursor {
        try self.start_watch();
        errdefer self.unwatch();
        var l = try self.lease(text);
        errdefer l.done();
        try bind_values(l.stmt(), args);
        return .{ .lease = l };
    }

    /// 统一契约：库在进程里，没有断线这回事
    pub fn ping(self: *Db) !void {
        _ = self;
    }

    pub fn last_insert_rowid(self: *const Db) i64 {
        return c.last_insert_rowid(self.handle);
    }

    pub fn changes(self: *const Db) i64 {
        return c.changes64(self.handle);
    }

    // 事务：begin 以后用 defer / errdefer 收尾——
    //     try db.begin();
    //     errdefer db.rollback();
    //     …
    //     try db.commit();
    pub fn begin(self: *Db) !void {
        return self.exec("begin");
    }

    pub fn commit(self: *Db) !void {
        return self.exec("commit");
    }

    pub fn rollback(self: *Db) void {
        self.exec("rollback") catch {};
    }
};

pub const Stmt = struct {
    handle: ?*c.stmt,
    db: *Db,

    pub fn finalize(self: *Stmt) void {
        _ = c.finalize(self.handle);
        self.handle = null;
    }

    /// 回到开头，可以再绑一组参数（已绑的值不清）
    pub fn reset(self: *Stmt) void {
        _ = c.reset(self.handle);
    }

    pub fn clear_bindings(self: *Stmt) void {
        _ = c.clear_bindings(self.handle);
    }

    /// 绑第 i 个参数（从 1 数）；v 的类型编译期选编码：整数、bool、浮点、文本和字节（[]const u8）、?T（null 绑 NULL）
    pub fn bind(self: *Stmt, i: i32, v: $T) !void {
        var rc: i32 = c.OK;
        if (#type_kind(T) == .optional) {
            if (v) |x| return self.bind(i, x);
            rc = c.bind_null(self.handle, i);
        } else if (#type_kind(T) == .bool) {
            rc = c.bind_int64(self.handle, i, if (v) 1 else 0);
        } else if (#type_kind(T) == .int) {
            switch (db.value_of(v)) { // 值放得进 i64 绑整数；宽的（u64 的大值、i128……）绑补零的十进制文本（同 bind_values）
                .int => |x| rc = c.bind_int64(self.handle, i, x),
                .big => |x| {
                    var buf: [80]u8 = undefined;
                    rc = bind_copy(self.handle, i, x.sortable_text(&buf));
                },
                else => unreachable,
            }
        } else if (#type_kind(T) == .float and #bits(T) > 64) {
            // f80 / f128：最短的十进制文本（REAL 是 f64，会丢精度；列不写类型，文本原样存）
            var buf: [64]u8 = undefined;
            rc = bind_copy(self.handle, i, fmt.buf_print(&buf, $"{v}") catch return error.bind_failed);
        } else if (#type_kind(T) == .float) {
            rc = c.bind_double(self.handle, i, v as f64);
        } else if (comptime db.is_decimal(T)) {
            // 十进制：写成文本（SQLite 没有十进制；存成 REAL 会丢精度）
            var buf: [160]u8 = undefined;
            const text = fmt.buf_print(&buf, $"{v}") catch return error.bind_failed;
            rc = bind_copy(self.handle, i, text);
        } else if (#has_method(T, "parse")) {
            // Date / DateTime / Uuid：写成 ISO 文本（SQLite 没有这些类型，文本排序就是时间顺序）。
            // 时刻换成 UTC、写到秒：…+08:00 和 …Z 按文字比既不相等、先后也不对；小数秒的 54.5Z 按文字排在 54Z 前面
            var buf: [64]u8 = undefined;
            const x = if (comptime T == DateTime) DateTime.from_unix(v.to_unix()) else v;
            const text = fmt.buf_print(&buf, $"{x}") catch return error.bind_failed;
            rc = bind_copy(self.handle, i, text);
        } else {
            // 文本 / 字节：交给 SQLite 复制（自己在 SQLite 的分配器里拷一份，用 sqlite3_free 释放，效果同 SQLITE_TRANSIENT）
            rc = bind_copy(self.handle, i, v);
        }
        if (rc == c.NOMEM) return error.out_of_memory;
        if (rc != c.OK) return error.bind_failed;
    }

    /// 绑二进制（BLOB）：SQLite 拷一份（同 bind_copy）
    pub fn bind_blob(self: *Stmt, i: i32, v: []const u8) !void {
        const raw = c.malloc64(if (v.len == 0) 1 else v.len) ?? return error.out_of_memory;
        mem.copy((raw as [*]u8)[0..v.len], v);
        const rc = c.bind_blob64(self.handle, i, raw, v.len, c.free);
        if (rc == c.NOMEM) return error.out_of_memory;
        if (rc != c.OK) return error.bind_failed;
    }

    /// 一次绑完（args 是元组，按位置：1、2、3…）
    pub fn bind_all(self: *Stmt, args: $A) !void {
        var i: i32 = 1;
        for f in #fields(A) {
            try self.bind(i, #field(args, f.name));
            i += 1;
        }
    }

    /// 绑参数、跑一遍（没有结果行的语句：insert / update / delete）、回到开头
    pub fn run(self: *Stmt, args: $A) !void {
        self.reset();
        try self.bind_all(args);
        try self.db.ready();
        const rc = c.step(self.handle);
        defer self.reset();
        if (rc != c.DONE and rc != c.ROW) try self.db.failed(error.step_failed);
    }

    /// 下一行；没有了是 false
    pub fn step(self: *Stmt) !bool {
        try self.db.ready();
        const rc = c.step(self.handle);
        if (rc == c.ROW) return true;
        if (rc == c.DONE) return false;
        try self.db.failed(error.step_failed);
    }

    /// 下一行，按位置解码成 Row（字段顺序就是列顺序）；没有了是 null
    pub fn next(self: *Stmt, Row: type) !?Row {
        if (!(try self.step())) return null;
        return try self.row(Row);
    }

    /// 当前行解码成 Row（sql.decode：字段顺序就是列顺序）
    pub fn row(self: *Stmt, Row: type) !Row {
        return db.decode(Row, self);
    }

    /// 结果有几列（没有结果行的语句是 0）
    pub fn column_count(self: *const Stmt) usize {
        return c.column_count(self.handle) as usize;
    }

    /// 第 i 列（从 0 数）叫什么：写了 as 的是别名；语句收尾以前有效
    pub fn column_name(self: *const Stmt, i: usize) []const u8 {
        return cstr.span(c.column_name(self.handle, i as i32) ?? return "");
    }

    /// 当前行第 i 列（从 0 数）读成 T；类型对不上是 type_mismatch。T 写 sql.Value 时是什么就给什么（列要到运行时才知道的语句）
    pub fn column(self: *Stmt, T: type, i: i32) !T {
        const kind = c.column_type(self.handle, i);
        if (T == db.Value) {
            if (kind == c.NULL) return .null_;
            if (kind == c.INTEGER) return .{ .int = c.column_int64(self.handle, i) };
            if (kind == c.FLOAT) return .{ .float = c.column_double(self.handle, i) };
            const n = c.column_bytes(self.handle, i) as usize;
            const p = c.column_blob(self.handle, i) ?? return if (kind == c.TEXT) .{ .text = "" } else .{ .bytes = "" };
            const raw = (p as [*]const u8)[0..n];
            return if (kind == c.TEXT) .{ .text = raw } else .{ .bytes = raw };
        }
        if (#type_kind(T) == .optional) {
            if (kind == c.NULL) return null;
            return try self.column(#elem(T), i);
        }
        if (kind == c.NULL) return error.type_mismatch;
        if (#type_kind(T) == .bool) {
            if (kind != c.INTEGER) return error.type_mismatch;
            return c.column_int64(self.handle, i) != 0;
        } else if (#type_kind(T) == .int) {
            if (kind == c.TEXT and (#bits(T) > 64 or (#bits(T) == 64 and !#is_signed(T)))) { // 宽整数放不进 i64 的值存成十进制文本
                const n: usize = c.column_bytes(self.handle, i) as usize;
                const t = c.column_text(self.handle, i) ?? return error.bad_value;
                return fmt.parse_int(T, (t as [*]const u8)[0..n], 10)
                    catch |e| return if (e == error.overflow) error.out_of_range
                    else error.bad_value;
            }
            if (kind != c.INTEGER) return error.type_mismatch;
            const v = c.column_int64(self.handle, i);
            if (!fits(T, v)) return error.out_of_range;
            return v as T;
        } else if (#type_kind(T) == .float) {
            if (kind == c.TEXT) { // f80 / f128 存成文本（别的浮点读到文本也照写法解）
                const n: usize = c.column_bytes(self.handle, i) as usize;
                const t = c.column_text(self.handle, i) ?? return error.bad_value;
                return fmt.parse_float(T, (t as [*]const u8)[0..n]) catch return error.bad_value;
            }
            if (kind != c.FLOAT and kind != c.INTEGER) return error.type_mismatch;
            return c.column_double(self.handle, i) as T;
        } else if (comptime db.is_decimal(T)) {
            // 十进制：存的是文本（精确）；整数也认；REAL（别的程序写的、SUM 这些算出来的）只有前十五位靠得住，照那么多位转
            if (kind == c.INTEGER) return c.column_int64(self.handle, i) as T;
            if (kind == c.FLOAT) {
                var buf: [64]u8 = undefined;
                const s = fmt.buf_print(&buf, $"{fifteen(c.column_double(self.handle, i))}") catch return error.bad_value;
                return decimal.parse(T, s) ?? return error.bad_value;
            }
            if (kind != c.TEXT) return error.type_mismatch;
            const n: usize = c.column_bytes(self.handle, i) as usize;
            const t = c.column_text(self.handle, i) ?? return error.bad_value;
            return decimal.parse(T, (t as [*]const u8)[0..n]) ?? return error.bad_value;
        } else if (#has_method(T, "parse")) {
            // Date / DateTime / Uuid 这类：文本（ISO 写法），按它的 parse 解
            if (kind != c.TEXT) return error.type_mismatch;
            const n: usize = c.column_bytes(self.handle, i) as usize;
            const t = c.column_text(self.handle, i) ?? return error.bad_value;
            return T.parse((t as [*]const u8)[0..n]) catch return error.bad_value;
        } else {
            // 文本 / 字节：指向 SQLite 的内部缓冲，到下一次 step / reset 前有效
            if (kind != c.TEXT and kind != c.BLOB) return error.type_mismatch;
            const n: usize = c.column_bytes(self.handle, i) as usize;
            if (n == 0) return "";
            if (kind == c.TEXT) {
                const t = c.column_text(self.handle, i) ?? return "";
                return (t as [*]const u8)[0..n];
            }
            const bl = c.column_blob(self.handle, i) ?? return "";
            return (bl as [*]const u8)[0..n];
        }
    }
};

// v（SQLite 的 INTEGER 都是 i64）放得进整数类型 T 吗
// 双精度保得住的十五位有效数字：几千笔金额加出来的 67330.37999999999 是 67330.38（SQLite 自己显示、Excel 也是十五位）
fn fifteen(x: f64) f64 {
    var buf: [32]u8 = undefined;
    const s = fmt.buf_print(&buf, $"{x:.14e}") catch return x;
    return fmt.parse_float(f64, s) catch x;
}

fn fits(T: type, v: i64) bool {
    if (#is_signed(T)) {
        if (#bits(T) >= 64) return true;
        const lim: i64 = 1 << (#bits(T) - 1);
        return v >= -lim and v < lim;
    }
    if (v < 0) return false;
    if (#bits(T) >= 63) return true;
    return v < (1 << #bits(T));
}

fn bind_copy(st: ?*c.stmt, i: i32, v: []const u8) i32 {
    const raw = c.malloc64(if (v.len == 0) 1 else v.len) ?? return c.NOMEM;
    const buf = raw as [*]u8;
    mem.copy(buf[0..v.len], v);
    return c.bind_text64(st, i, buf as [*:0]const u8, v.len, c.free, c.UTF8 as u8);
}
