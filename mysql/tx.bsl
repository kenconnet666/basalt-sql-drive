//*
事务（参照 pgx 的 Tx、rust-postgres 的 Transaction；和 basalt-postgres 的 tx.bsl 一个写法）：begin 返回一个 Tx，用 defer 收尾——
没提交就回滚，提交过的 rollback 是空操作；嵌套的事务是 SAVEPOINT。

    var tx = try tx.begin(&conn, .{});           // START TRANSACTION；选项：隔离级别、只读
    defer tx.rollback();                         // 没 commit 就回滚（commit 以后什么也不做）
    …
    var sp = try tx.savepoint();                 // 嵌套：SAVEPOINT / RELEASE SAVEPOINT / ROLLBACK TO SAVEPOINT
    defer sp.rollback();
    try sp.commit();
    try tx.commit();

内层事务要在外层提交之前结束（defer 放在内层自己的函数里）。MySQL 的 DDL（create table 这类）会隐式提交，事务里别写。
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import .conn.{Conn};

pub const Isolation = enum { default, read_uncommitted, read_committed, repeatable_read, serializable };

pub const Options = struct {
    isolation: Isolation = .default,
    read_only: bool = false,
};

pub const Tx = struct {
    conn: *Conn,
    depth: u32 = 0, // 0 是最外层的事务；> 0 是第几层 savepoint
    name: [24]u8 = undefined,
    name_len: usize = 0,
    closed: bool = false,
    next_savepoint: u32 = 0,

    /// 嵌套事务：SAVEPOINT。返回的 Tx 提交 = RELEASE SAVEPOINT，回滚 = ROLLBACK TO SAVEPOINT
    pub fn savepoint(self: *Tx) !Tx {
        if (self.closed) return error.tx_closed;
        self.next_savepoint += 1;
        var sp = Tx{ .conn = self.conn, .depth = self.depth + 1 };
        const label = fmt.alloc_print(self.conn.a, $"bsl_sp_{self.depth + 1}_{self.next_savepoint}");
        defer mem.free(self.conn.a, label);
        for ch, i in label, [0..) { sp.name[i] = ch; }
        sp.name_len = label.len;
        try run_fmt(self.conn, $"savepoint {label}");
        return sp;
    }

    /// 提交（最外层是 COMMIT，嵌套的是 RELEASE SAVEPOINT）；已经结束过再调是 error.tx_closed
    pub fn commit(self: *Tx) !void {
        if (self.closed) return error.tx_closed;
        self.closed = true;
        if (self.depth == 0) return run(self.conn, "commit");
        return run_fmt(self.conn, $"release savepoint {self.name[0..self.name_len]}");
    }

    /// 回滚：没提交过才做；错误吞掉（用在 defer 里）
    pub fn rollback(self: *Tx) void {
        if (self.closed) return;
        self.closed = true;
        if (self.depth == 0) {
            run(self.conn, "rollback") catch {};
        } else {
            run_fmt(self.conn, $"rollback to savepoint {self.name[0..self.name_len]}") catch {};
        }
    }
};

// 拼好 SQL（用完放掉）再跑
fn run_fmt(conn: *Conn, text: fmt.Interp) !void {
    const sql = fmt.alloc_print(conn.a, text);
    defer mem.free(conn.a, sql);
    return run(conn, sql);
}

fn run(conn: *Conn, sql: []const u8) !void {
    var r = try conn.query(sql);
    r.deinit();
}

/// 开始一个事务（隔离级别用 SET TRANSACTION 设在下一个事务上，再 START TRANSACTION）
pub fn begin(conn: *Conn, opts: Options) !Tx {
    if (opts.isolation != .default) {
        try run(conn, switch (opts.isolation) {
            .read_uncommitted => "set transaction isolation level read uncommitted",
            .read_committed => "set transaction isolation level read committed",
            .repeatable_read => "set transaction isolation level repeatable read",
            else => "set transaction isolation level serializable",
        });
    }
    try run(conn, if (opts.read_only) "start transaction read only" else "start transaction");
    return .{ .conn = conn };
}
