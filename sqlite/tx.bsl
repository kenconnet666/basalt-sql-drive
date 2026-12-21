//*
事务（和 basalt-postgres / basalt-mysql 的 tx.bsl 一个写法，参照 rusqlite 的 Transaction）：begin 返回一个 Tx，用 defer 收尾——
没提交就回滚，提交过的 rollback 是空操作；嵌套的事务是 SAVEPOINT。

    var tx = try tx.begin(&db, .{ .mode = .immediate });   // BEGIN IMMEDIATE：一开始就拿写锁，别的连接要写会等（配 busy_timeout）或报 busy
    defer tx.rollback();
    try db.exec("insert …");
    var sp = try tx.savepoint();
    defer sp.rollback();
    try sp.commit();
    try tx.commit();

SQLite 的事务没有隔离级别可选（同一时刻只有一个写者）；选的是什么时候拿写锁：deferred（第一次写才拿，默认）、immediate（一开始就拿）、exclusive（连读也挡）。
内层事务要在外层提交之前结束。
*//

import std.core.fmt;
import std.core.mem;
import std.core.c as cstr;
import .index.{Db};

pub const Mode = enum { deferred, immediate, exclusive };

pub const Options = struct {
    mode: Mode = .deferred,
};

pub const Tx = struct {
    db: *Db,
    depth: u32 = 0, // 0 是最外层的事务；> 0 是第几层 savepoint
    name: [24]u8 = undefined,
    name_len: usize = 0,
    closed: bool = false,
    next_savepoint: u32 = 0,

    /// 嵌套事务：SAVEPOINT。返回的 Tx 提交 = RELEASE，回滚 = ROLLBACK TO
    pub fn savepoint(self: *Tx) !Tx {
        if (self.closed) return error.tx_closed;
        self.next_savepoint += 1;
        var sp = Tx{ .db = self.db, .depth = self.depth + 1 };
        const label = fmt.alloc_print(mem.c_allocator(), $"bsl_sp_{self.depth + 1}_{self.next_savepoint}");
        defer mem.free(mem.c_allocator(), label);
        for ch, i in label, [0..) { sp.name[i] = ch; }
        sp.name_len = label.len;
        try run_fmt(self.db, $"savepoint {label}");
        return sp;
    }

    /// 提交（最外层是 COMMIT，嵌套的是 RELEASE）；已经结束过再调是 error.tx_closed
    pub fn commit(self: *Tx) !void {
        if (self.closed) return error.tx_closed;
        self.closed = true;
        if (self.depth == 0) return self.db.exec("commit");
        return run_fmt(self.db, $"release savepoint {self.name[0..self.name_len]}");
    }

    /// 回滚：没提交过才做；错误吞掉（用在 defer 里）
    pub fn rollback(self: *Tx) void {
        if (self.closed) return;
        self.closed = true;
        if (self.depth == 0) {
            self.db.exec("rollback") catch {};
        } else {
            run_fmt(self.db, $"rollback to savepoint {self.name[0..self.name_len]}") catch {};
        }
    }
};

// 拼好 SQL（SQLite 的 exec 要结尾是 0 的，用完放掉）再跑
fn run_fmt(db: *Db, text: fmt.Interp) !void {
    const a = mem.c_allocator();
    const sql = fmt.alloc_print(a, text);
    defer mem.free(a, sql);
    const z = cstr.dupe_z(a, sql);
    defer cstr.free_z(a, z);
    return db.exec(z);
}

/// 开始一个事务
pub fn begin(db: *Db, opts: Options) !Tx {
    try db.exec(switch (opts.mode) {
        .deferred => "begin deferred",
        .immediate => "begin immediate",
        .exclusive => "begin exclusive",
    });
    return .{ .db = db };
}
