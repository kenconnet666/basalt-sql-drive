// 事务：提交、回滚、defer 自动回滚、savepoint 嵌套、开始方式；SQLite（:memory:）
import std.core.testing;

fn count(db: *Db) !i64 {
    var q = try db.prepare("select count(*) from tx_t");
    defer q.finalize();
    _ = try q.step();
    return q.row(i64);
}

fn insert_then_fail(db: *Db) !void {
    var tx = try begin_tx(db, .{});
    defer tx.rollback(); // 没走到 commit：函数出错返回时自动回滚
    try db.exec("insert into tx_t values (100)");
    return error.boom;
}

fn inner(db: *Db, tx: *Tx, keep: bool) !void {
    var sp = try tx.savepoint();
    defer sp.rollback(); // 没 commit 就 ROLLBACK TO
    try db.exec("insert into tx_t values (2)");
    if (keep) try sp.commit();
}

fn nested(db: *Db, keep_inner: bool) !void {
    var tx = try begin_tx(db, .{});
    defer tx.rollback();
    try db.exec("insert into tx_t values (1)");
    try inner(db, &tx, keep_inner);
    try tx.commit();
}

fn commit_again_fails(tx: *Tx) bool {
    tx.commit() catch return true;
    return false;
}

fn fails(db: *Db) bool {
    insert_then_fail(db) catch return true;
    return false;
}

test "事务：提交、回滚、defer 自动回滚、savepoint、开始方式、重复提交" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table tx_t(id integer)");
    var tx = try begin_tx(&db, .{ .mode = .immediate });
    try db.exec("insert into tx_t values (1)");
    try tx.commit();
    try #expect((try count(&db)) == 1);
    try #expect(commit_again_fails(&tx));
    tx.rollback(); // 已经结束：什么也不做
    try #expect((try count(&db)) == 1);
    var tx2 = try begin_tx(&db, .{});
    try db.exec("insert into tx_t values (2)");
    tx2.rollback();
    try #expect((try count(&db)) == 1);
    try #expect(fails(&db));
    try #expect((try count(&db)) == 1);
    try db.exec("delete from tx_t");
    try nested(&db, true);
    try #expect((try count(&db)) == 2);
    try db.exec("delete from tx_t");
    try nested(&db, false);
    try #expect((try count(&db)) == 1);
    var ex = try begin_tx(&db, .{ .mode = .exclusive });
    ex.rollback();
}
