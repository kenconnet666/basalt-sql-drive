// Db / Stmt 的端到端测试：建表、绑参数、按位置解码成结构体、NULL、事务回滚。

import std.core.time;
import std.core.bytes;
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import sql as contract;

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
    try #expect(row.d.year == 2024
        and row.d.day == 6
        and row.ts.hour == 10
        and row.ts.minute == 30
        and row.u.version() == 4
        and row.nd == null);
}

const Counted = struct { n: i64, at: usize };

fn count_at(db: *Db, sql: []const u8, n: i64) !Counted {
    var l = try db.lease(sql);
    defer l.done();
    const st = l.stmt();
    try st.bind(1, n);
    _ = try st.step();
    return .{ .n = try st.row(i64), .at = #int_from_ptr(st.handle.!) };
}

fn count_of(db: *Db, sql: []const u8, n: i64) !i64 {
    return (try count_at(db, sql, n)).n;
}

test "语句缓存：同样的 SQL 复用、参数每次重绑、满了淘汰最久没用的" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, v integer)");
    try db.exec("insert into t(v) values (1), (5), (9)");
    // 同一条 SQL 连借多次：第二次起命中缓存（槽里 st 不变），绑的参数不串
    var first: usize = 0;
    for i in [0..4) {
        const want: i64 = if (i % 2 == 0) 2 else 1; // v > 4 的行数：n = 4 → 2，n = 6 → 1
        const n: i64 = if (i % 2 == 0) 4 else 6;
        const r = try count_at(&db, "select count(*) from t where v > ?", n);
        try #expect(r.n == want);
        if (i == 0) first = r.at;
        try #expect(r.at == first); // 同一个 sqlite3_stmt
    }
    // 不同的 SQL 把缓存填满再多一条：不报错，每条都对
    for k in [0..40) {
        const sql = fmt.alloc_print(testing.allocator(), $"select count(*) from t where v > ? and {k} = {k}");
        defer mem.free(testing.allocator(), sql);
        try #expect((try count_of(&db, sql, 0)) == 3);
    }
    var used: usize = 0;
    for sl in db.slots { if (sl.sql != null) used += 1; }
    try #expect(used == 32);
}

test "语句缓存：同一条正被借着时再借是不缓存的新语句，各自的结果互不影响" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, v integer)");
    try db.exec("insert into t(v) values (1), (5), (9)");
    var a = try db.lease("select v from t where v > ? order by v");
    var b = try db.lease("select v from t where v > ? order by v");
    try #expect(a.slot != null and b.slot == null);
    try a.stmt().bind(1, 0 as i64);
    try b.stmt().bind(1, 6 as i64);
    try #expect(try a.stmt().step());
    try #expect((try a.stmt().row(i64)) == 1);
    try #expect(try b.stmt().step());
    try #expect((try b.stmt().row(i64)) == 9);
    b.done();
    a.done();
    // 还回去以后可以再借，是缓存里的那条
    var again = try db.lease("select v from t where v > ? order by v");
    try #expect(again.slot != null);
    again.done();
}

test "限时、取消（set_limit）：跑着的语句停下，报 timed_out / canceled；已经取消的不跑；之后照常能用" {
    var c = try Db.open(":memory:");
    defer c.close();
    const endless = "with recursive n(i) as (select 1 union all select i + 1 from n) select count(*) from n";
    c.set_limit(.{ .within_ms = 50 });
    if (c.execute(endless, &.{})) |_| try #expect(false) else |e| try #expect(e == error.timed_out);
    var stop = contract.Canceler{};
    stop.cancel();
    c.set_limit(.{ .canceler = &stop });
    if (c.execute("select 1", &.{})) |_| try #expect(false) else |e| try #expect(e == error.canceled);
    try c.command("begin"); // 控制语句不受限制
    try c.command("rollback");
    c.set_limit(.{});
    const one = try contract.all(testing.allocator(), &c, "select 1", &.{}, i64);
    defer mem.free(testing.allocator(), one);
    try #expect(one[0] == 1);
}

test "列要到运行时才知道的语句：列名、是什么给什么" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, name text, score real, data blob); insert into t values (1, 'ada', 1.5, x'00ff'), (2, null, 2, '')");
    var rows = try db.cursor("select id, name as who, score, data, typeof(id) from t order by id", &.{});
    defer rows.deinit();
    try #expect(rows.column_count() == 5 and rows.column_name(1) == "who" and rows.column_name(4) == "typeof(id)");
    try #expect(try rows.next());
    try #expect((try rows.column(contract.Value, 0)).int == 1);
    try #expect((try rows.column(contract.Value, 1)).text == "ada");
    try #expect((try rows.column(contract.Value, 2)).float == 1.5);
    try #expect((try rows.column(contract.Value, 3)).bytes == "\x00\xff");
    try #expect(try rows.next());
    try #expect((try rows.column(contract.Value, 1)) is .null_ and (try rows.column(contract.Value, 3)).text == "");
}

test "十进制：存的是文本、一位不差；几千笔加出来的是双精度，照靠得住的十五位给，没有尾巴" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec("create table t(id integer primary key, price text)");
    var tx = try db.prepare("insert into t(price) values (?)");
    defer tx.finalize();
    var exact: d64 = 0;
    for i in [0 as i32 .. 3000) {
        const price = ((i * 7919) % 20000 + 1) as d64 / 100;
        exact += price;
        try tx.run(.{price});
    }
    var q = try db.prepare("select sum(price), sum(price) * 3, 0.1 + 0.2, max(price), 1e21 from t");
    defer q.finalize();
    const r = (try q.next(.{ d64, d64, d64, d64, d128 })).!;
    try #expect(r.0 == exact and r.1 == exact * 3 and r.2 == 0.3 and r.4 == 1e21);
}
