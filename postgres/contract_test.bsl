// 统一契约（sql.Conn）：sql 包照契约写的泛型用法按这个驱动展开（连 WSL 里的测试容器，没有就跳过；表名带 contract_ 前缀，不和别的测试抢）

import std.core.collections.{List};
import std.core.mem;
import std.core.testing;
import std.io;
import sql;

const Person = struct { name: []const u8, age: ?i64 };

fn roundtrip(a: mem.Allocator, conn: *$C) !void where C: sql.Conn {
    _ = try sql.exec(conn, "drop table if exists contract_people", &.{});
    _ = try sql.exec(conn, "create table contract_people(id serial primary key, name text, age bigint)", &.{});
    const r = try sql.exec(conn, "insert into contract_people(name, age) values ($1, $2), ($3, $4)", &.{
        sql.value_of("ada"), sql.value_of(36 as i64), sql.value_of("bob"), sql.Value.null_
    });
    try #expect(r.affected == 2 and r.last_insert_id == null);
    const all = try sql.all(a, conn, "select name, age from contract_people order by id", &.{}, Person);
    try #expect(all.len == 2 and all[0].name == "ada" and all[0].age.! == 36 and all[1].age == null);
    const one = try sql.one(
        a,
        conn,
        "select name, age from contract_people where name = $1",
        &.{sql.value_of("bob")},
        Person
    );
    try #expect(one.!.name == "bob");
    try #expect((try sql.one(
        a,
        conn,
        "select name, age from contract_people where name = $1",
        &.{sql.value_of("eve")},
        Person
    )) == null);
    const n = try sql.exec(conn, "update contract_people set age = $1 where age is null", &.{sql.value_of(7 as i64)});
    try #expect(n.affected == 1);
    try conn.ping();
    _ = try sql.exec(conn, "drop table contract_people", &.{});
}

test "统一契约：exec、all、one（NULL、影响行数、新行 id、ping）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var conn = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch return;
    defer conn.close();
    try roundtrip(arena.allocator(), &conn);
}

test "grid：各列照数据库的类型是哪一种值；列名" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var conn = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch return;
    defer conn.close();
    const g = try sql.grid(
        a,
        &conn,
        "select 7::int8 as n, 1.5::float8 as f, 2.50::numeric as d, true as b, 'hi' as t, '\\x0102'::bytea as x, date '2026-12-29' as day, null as none",
        &.{},
        10
    );
    try #expect(g.names.len == g.rows[0].len and g.names[0] == "n" and g.names[^1] == "none" and !g.more);
    var out = List(u8).init(a);
    for v in g.rows[0] { out.print($"{#tag_name(v)}={v} "); }
    try #expect(out.items == "int=7 float=1.5 dec=2.50 boolean=true text=hi bytes=\\x0102 date=2026-12-29 null_=NULL ");
    const none = try sql.grid(a, &conn, "select 1 as a, 2 as b where 1 = 0", &.{}, 3);
    try #expect(none.names.len == 2 and none.names[1] == "b" and none.rows.len == 0);
}
