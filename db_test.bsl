// Db / Stmt 的端到端测试：建表、绑参数、按位置解码成结构体、NULL、事务回滚。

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
