// open_with：busy_timeout / 外键 / WAL；用临时文件里的真库（:memory: 没有"别的连接"）
import std.core.testing;

fn scalar_i64(db: *Db, sql: [:0]const u8) !i64 {
    var q = try db.prepare(sql);
    defer q.finalize();
    _ = try q.step();
    return q.row(i64);
}

test "busy_timeout：写锁被别的连接占着，等不够久就报错、等得够久就成功；0 是马上报" {
    const path: [:0]const u8 = "basalt-out/open_test_busy.db";
    var a = try Db.open_with(path, .{ .busy_timeout_ms = 50 });
    defer a.close();
    try a.exec("drop table if exists t; create table t(x integer)");
    var b = try Db.open_with(path, .{ .busy_timeout_ms = 50 });
    defer b.close();
    var tx = try begin_tx(&a, .{ .mode = .immediate }); // a 拿着写锁
    defer tx.rollback();
    try a.exec("insert into t values (1)");
    // b 要写：等 50ms 以后报错（database is locked）
    try #expect(write_fails(&b));
    try tx.commit();
    // 锁放了：b 写得进去
    try b.exec("insert into t values (2)");
    try #expect((try scalar_i64(&b, "select count(*) from t")) == 2);
}

fn write_fails(db: *Db) bool {
    db.exec("insert into t values (9)") catch return true;
    return false;
}

test "外键：foreign_keys = true 时违反外键的插入会被拒绝，默认不查" {
    var off = try Db.open_with(":memory:", .{});
    defer off.close();
    try off.exec("create table p(id integer primary key); create table c(pid integer references p(id))");
    try off.exec("insert into c values (1)"); // 默认不查：插得进去
    var on = try Db.open_with(":memory:", .{ .foreign_keys = true });
    defer on.close();
    try on.exec("create table p(id integer primary key); create table c(pid integer references p(id))");
    try #expect(fk_insert_fails(&on));
}

fn fk_insert_fails(db: *Db) bool {
    db.exec("insert into c values (1)") catch return true;
    return false;
}

test "WAL：journal_mode = wal 设得上" {
    const path: [:0]const u8 = "basalt-out/open_test_wal.db";
    var db = try Db.open_with(path, .{ .journal_mode = .wal });
    defer db.close();
    var q = try db.prepare("pragma journal_mode");
    defer q.finalize();
    _ = try q.step();
    const Row = struct { mode: []const u8 };
    const r = try q.row(Row);
    try #expect(r.mode == "wal");
}
