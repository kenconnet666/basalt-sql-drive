// 统一契约（sql.Conn）：sql 包照契约写的泛型用法按 sqlite.Db 展开。PG / MySQL 的同样的测试在它们的 conn_test.bsl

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
