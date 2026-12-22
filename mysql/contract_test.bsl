// 统一契约（sql.Conn）：sql 包照契约写的泛型用法按这个驱动展开（连 WSL 里的测试容器，没有就跳过；表名带 contract_ 前缀，不和别的测试抢）

import std.core.mem;
import std.core.testing;
import std.io;
import sql;

const Person = struct { name: []const u8, age: ?i64 };

fn roundtrip(a: mem.Allocator, conn: *$C) !void where C: sql.Conn {
    _ = try sql.exec(conn, "drop table if exists contract_people", &.{});
    _ = try sql.exec(
        conn,
        "create table contract_people(id bigint primary key auto_increment, name varchar(20), age bigint)",
        &.{}
    );
    const r = try sql.exec(conn, "insert into contract_people(name, age) values (?, ?), (?, ?)", &.{
        sql.value_of("ada"), sql.value_of(36 as i64), sql.value_of("bob"), sql.Value.null_
    });
    try #expect(r.affected == 2 and r.last_insert_id.! >= 1);
    const all = try sql.all(a, conn, "select name, age from contract_people order by id", &.{}, Person);
    try #expect(all.len == 2 and all[0].name == "ada" and all[0].age.! == 36 and all[1].age == null);
    const one = try sql.one(
        a,
        conn,
        "select name, age from contract_people where name = ?",
        &.{sql.value_of("bob")},
        Person
    );
    try #expect(one.!.name == "bob");
    try #expect((try sql.one(
        a,
        conn,
        "select name, age from contract_people where name = ?",
        &.{sql.value_of("eve")},
        Person
    )) == null);
    const n = try sql.exec(conn, "update contract_people set age = ? where age is null", &.{sql.value_of(7 as i64)});
    try #expect(n.affected == 1);
    try conn.ping();
    _ = try sql.exec(conn, "drop table contract_people", &.{});
}

test "统一契约：exec、all、one（NULL、影响行数、新行 id、ping）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var conn = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch return;
    defer conn.close();
    try roundtrip(arena.allocator(), &conn);
}
