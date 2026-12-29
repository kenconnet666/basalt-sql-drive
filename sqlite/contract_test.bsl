// 统一契约（sql.Conn）：sql 包照契约写的泛型用法按 sqlite.Db 展开。PG / MySQL 的同样的测试在它们的 conn_test.bsl

import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.testing;
import sql;

const Person = struct { name: []const u8, age: ?i64 };

// 跟数据库无关的代码：只认 sql.Conn
fn roundtrip(a: mem.Allocator, conn: *$C) !void where C: sql.Conn {
    _ = try sql.exec(conn, "create table people(id integer primary key, name text, age integer)", &.{});
    const r = try sql.exec(conn, "insert into people(name, age) values (?, ?), (?, ?)", &.{
        sql.value_of("ada"), sql.value_of(36 as i64), sql.value_of("bob"), sql.Value.null_
    });
    try #expect(r.affected == 2 and r.last_insert_id.! == 2);
    const all = try sql.all(a, conn, "select name, age from people order by id", &.{}, Person);
    try #expect(all.len == 2 and all[0].name == "ada" and all[0].age.! == 36 and all[1].age == null);
    const one = try sql.one(a, conn, "select name, age from people where name = ?", &.{sql.value_of("bob")}, Person);
    try #expect(one.!.name == "bob");
    try #expect((try sql.one(
        a,
        conn,
        "select name, age from people where name = ?",
        &.{sql.value_of("eve")},
        Person
    )) == null);
    const n = try sql.exec(conn, "update people set age = ? where age is null", &.{sql.value_of(true)});
    try #expect(n.affected == 1);
    try conn.ping();
}

test "统一契约：exec、all、one 在 SQLite 上（布尔参数、NULL、影响行数、rowid）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var db = try Db.open(":memory:");
    defer db.close();
    try roundtrip(arena.allocator(), &db);
}

test "grid：不知道形状的结果——列名、各列照数据库的类型是哪一种值；到上限就停、说还有" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var db = try Db.open(":memory:");
    defer db.close();
    const g = try sql.grid(a, &db, "select 1 as n, 1.5 as f, 'hi' as t, x'0102' as x, null as none", &.{}, 10);
    try #expect(g.names.len == 5 and g.names[0] == "n" and g.names[4] == "none" and g.rows.len == 1 and !g.more);
    try #expect(#tag_name(g.rows[0][0]) == "int" and #tag_name(g.rows[0][3]) == "bytes");
    var line = mem.Arena.init(a);
    defer line.deinit();
    const text = fmt.alloc_print(
        line.allocator(), $"{g.rows[0][0]} {g.rows[0][1]} {g.rows[0][2]} {g.rows[0][3]} {g.rows[0][4]}"
    );
    try #expect(text == "1 1.5 hi \\x0102 NULL");
    try #expect((try json.to_text(a, g.rows[0])) == "[1,1.5,\"hi\",\"\\\\x0102\",null]");
    const long = "with recursive c(x) as (select 1 union all select x + 1 from c where x < 9) select x from c";
    const some = try sql.grid(a, &db, long, &.{}, 3);
    try #expect(some.rows.len == 3 and some.more and some.rows[2][0].int == 3);
    const none = try sql.grid(a, &db, "select 1 as a, 2 as b where 0", &.{}, 3);
    try #expect(none.names.len == 2 and none.rows.len == 0);
}
