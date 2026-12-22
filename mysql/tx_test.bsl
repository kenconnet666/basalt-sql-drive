// 事务：提交、回滚、defer 自动回滚、savepoint 嵌套、选项；对真 MySQL（连不上就跳过）
import std.core.testing;
import std.io;
import sql as db;

fn open_conn() ?Conn {
    return Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch null;
}

fn exec(c: *Conn, sql: []const u8) !void {
    var r = try c.query(sql);
    r.deinit();
}

fn count(c: *Conn) !i64 {
    var r = try c.query("select count(*) from tx_t");
    defer r.deinit();
    return db.parse_text(i64, r.get(0, 0));
}

fn insert_then_fail(c: *Conn) !void {
    var tx = try begin(c, .{});
    defer tx.rollback(); // 没走到 commit：函数出错返回时自动回滚
    try exec(c, "insert into tx_t values (100)");
    return error.boom;
}

// 内层先结束再提交外层：内层的 defer 在它自己的函数结束时跑
fn inner(c: *Conn, tx: *Tx, keep: bool) !void {
    var sp = try tx.savepoint();
    defer sp.rollback(); // 没 commit 就 ROLLBACK TO
    try exec(c, "insert into tx_t values (2)");
    if (keep) try sp.commit();
}

fn nested(c: *Conn, keep_inner: bool) !void {
    var tx = try begin(c, .{});
    defer tx.rollback();
    try exec(c, "insert into tx_t values (1)");
    try inner(c, &tx, keep_inner);
    try tx.commit();
}

test "事务：提交、回滚、defer 自动回滚、savepoint、选项、重复提交" {
    var conn = open_conn() ?? return;
    defer conn.close();
    try exec(&conn, "drop table if exists tx_t");
    try exec(&conn, "create table tx_t(id int) engine=innodb"); // DDL 会隐式提交：放在事务外
    var tx = try begin(&conn, .{});
    try exec(&conn, "insert into tx_t values (1)");
    try tx.commit();
    try #expect((try count(&conn)) == 1);
    try #expect(commit_again_fails(&tx));
    tx.rollback(); // 已经结束：什么也不做
    try #expect((try count(&conn)) == 1);
    var tx2 = try begin(&conn, .{});
    try exec(&conn, "insert into tx_t values (2)");
    tx2.rollback();
    try #expect((try count(&conn)) == 1);
    try #expect(fails(&conn));
    try #expect((try count(&conn)) == 1);
    try exec(&conn, "delete from tx_t");
    try nested(&conn, true);
    try #expect((try count(&conn)) == 2);
    try exec(&conn, "delete from tx_t");
    try nested(&conn, false);
    try #expect((try count(&conn)) == 1);
    var ro = try begin(&conn, .{ .read_only = true, .isolation = .serializable });
    defer ro.rollback();
    try #expect(write_fails(&conn));
}

fn commit_again_fails(tx: *Tx) bool {
    tx.commit() catch return true;
    return false;
}

fn fails(c: *Conn) bool {
    insert_then_fail(c) catch return true;
    return false;
}

fn write_fails(c: *Conn) bool {
    exec(c, "insert into tx_t values (9)") catch return true;
    return false;
}
