//*
事务（参照 pgx 的 Tx、rust-postgres 的 Transaction）：begin 返回一个 Tx，用 defer 收尾——没提交就回滚，提交过的 rollback 是空操作；
嵌套的事务是 SAVEPOINT。

    var tx = try tx.begin(&conn, .{});           // BEGIN；选项：隔离级别、只读、可延迟
    defer tx.rollback();                         // 没 commit 就回滚（commit 以后什么也不做）
    var r = try conn.query_params("insert into t values ($1)", &.{"x"});
    r.deinit();
    var sp = try tx.savepoint();                 // 嵌套：SAVEPOINT / RELEASE / ROLLBACK TO
    defer sp.rollback();
    …
    try sp.commit();
    try tx.commit();
*//

import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import .conn.{Conn};

pub const Isolation = enum { default, read_committed, repeatable_read, serializable };

pub const Options = struct {
    isolation: Isolation = .default,
    read_only: bool = false,
    deferrable: bool = false, // 只对 serializable + read_only 有意义（PG 的 DEFERRABLE）
};

pub const Tx = struct {
    conn: *Conn,
    depth: u32 = 0, // 0 是最外层的事务；> 0 是第几层 savepoint
    name: [24]u8 = undefined,
    name_len: usize = 0,
    closed: bool = false,
    next_savepoint: u32 = 0,

    /// 嵌套事务：SAVEPOINT。返回的 Tx 提交 = RELEASE，回滚 = ROLLBACK TO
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

/// 开始一个事务
pub fn begin(conn: *Conn, opts: Options) !Tx {
    var sql = List(u8).init(conn.a);
    defer sql.deinit();
    sql.append_slice("begin");
    if (opts.isolation != .default) {
        sql.append_slice(switch (opts.isolation) {
            .read_committed => " isolation level read committed",
            .repeatable_read => " isolation level repeatable read",
            else => " isolation level serializable",
        });
    }
    if (opts.read_only) sql.append_slice(" read only");
    if (opts.deferrable) sql.append_slice(" deferrable");
    try run(conn, sql.items);
    return .{ .conn = conn };
}
