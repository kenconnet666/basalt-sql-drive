// Db / Stmt 的端到端测试：建表、绑参数、按位置解码成结构体、NULL、事务回滚。

import std.core.time;
import std.core.bytes;

const Row = struct { name: []const u8, age: ?i64, ok: bool, score: f64 };

test "插入和按位置解码" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, name text, age integer, ok integer, score real)");
    const some_age: ?i64 = 36;
    const no_age: ?i64 = null;
    var ins = try db.prepare("insert into t(name, age, ok, score) values (?, ?, ?, ?)");
    defer ins.finalize();
    try ins.run(.{ "ada", some_age, true, 1.5 as f64 });
    try ins.run(.{ "bob", no_age, false, 2.25 as f64 });
    var q = try db.prepare("select name, age, ok, score from t order by id");
    defer q.finalize();
    const a = (try q.next(Row)).!;
    try #expect(a.name == "ada" and a.age.! == 36 and a.ok and a.score == 1.5);
    const b = (try q.next(Row)).!;
    try #expect(b.name == "bob" and b.age == null and !b.ok and b.score == 2.25);
    try #expect((try q.next(Row)) == null);
}

test "类型对不上是 type_mismatch" {
    var db = try Db.open(":memory:");
    defer db.close();
    var q = try db.prepare("select 'x'");
    defer q.finalize();
    try #expect(try q.step());
    _ = q.column(i64, 0) catch |e| {
        try #expect(e == error.type_mismatch);
        return;
    };
    try #expect(false);
}

test "事务回滚" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(x integer)");
    try db.begin();
    try db.exec("insert into t values (1)");
    db.rollback();
    var q = try db.prepare("select count(*) from t");
    defer q.finalize();
    try #expect(try q.step());
    try #expect((try q.column(i64, 0)) == 0);
}

test "Date / DateTime / Uuid：绑成 ISO 文本、读回来按 parse 解" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(d text, ts text, u text, nd text)");
    var st = try db.prepare("insert into t values (?, ?, ?, ?)");
    defer st.finalize();
    const d = time.Date{ .year = 2024, .month = 5, .day = 6 };
    const ts = try time.DateTime.parse("2026-12-20T10:30:00Z");
    const u = try bytes.Uuid.parse("550e8400-e29b-41d4-a716-446655440000");
    const none: ?time.Date = null;
    try st.run(.{ d, ts, u, none });
    var q = try db.prepare("select d, ts, u, nd from t");
    defer q.finalize();
    const TRow = struct { d: time.Date, ts: time.DateTime, u: bytes.Uuid, nd: ?time.Date };
    const row = (try q.next(TRow)).!;
    try #expect(row.d.year == 2024 and row.d.day == 6 and row.ts.hour == 10 and row.ts.minute == 30 and row.u.version() == 4 and row.nd == null);
}
