// 直接调 SQLite 的 C 接口的冒烟测试：开 :memory:、建表、插入、查询、读列。
// #output: rows: ada 36 bob NULL
import std.io;
import c;
import std.core.c as cstr;

pub fn main() !void {
    var db: ?*c.sqlite3 = null;
    if (c.open(":memory:", &db) != c.OK) return error.open_failed;
    defer _ = c.close(db);
    var err: ?[*]u8 = null;
    if (c.exec(db, "create table t(id integer primary key, name text, age integer)", null, null, &err) != c.OK)
        return error.exec_failed;
    if (c.exec(db, "insert into t(name, age) values ('ada', 36), ('bob', null)", null, null, &err) != c.OK)
        return error.exec_failed;

    var st: ?*c.stmt = null;
    if (c.prepare_v2(db, "select name, age from t order by id", -1, &st, null) != c.OK) return error.prepare_failed;
    defer _ = c.finalize(st);
    var n: u32 = 0;
    io.print("rows:");
    var count: u32 = 0;
    while (c.step(st) == c.ROW) : (n += 1) {
        count += 1;
        const name = cstr.span(c.column_text(st, 0).! as [*:0]const u8);
        io.print($" {name}");
        if (c.column_type(st, 1) == c.NULL) io.print(" NULL") else io.print($" {c.column_int64(st, 1)}");
    }
    _ = count;
    io.println("");
}
