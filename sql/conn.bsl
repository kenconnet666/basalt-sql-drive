//*
驱动的统一契约，和照着契约写的通用用法。

**契约**（`Conn`、`Rows` 两个接口，按结构满足、不写 impl）：
- `execute(text, args) !Exec`：没有结果行的语句，给影响的行数和新行的 id（数据库给得出的话）；
- `cursor(text, args) !Rows`：有结果行的语句，给一个游标：`next()` 走到下一行，`column(T, i)` 读当前行的第 i 列（row.bsl 的 decode 认它；
  T 写 `Value` 是照数据库给的类型读），`column_count()`、`column_name(i)` 是有哪几列（走过第一次 next 以后有），用完 `deinit()`；
- `command(text)`：不带参数、没有结果行的控制语句（BEGIN、COMMIT、SAVEPOINT、SET……）走各家的文本协议——
  MySQL 的预处理协议不认所有语句（事务控制这类），上层（basalt-query 的事务）经它发；
- `set_limit(Limit)`：之后的 execute / cursor 最多跑多久、看着哪个 Canceler（wire.bsl）；到了叫数据库停下这一条，报 `error.timed_out` / `error.canceled`，
  连接照常能用；command 不受限制；
- 语句被数据库拒绝时报的错误，三家一样（调用的人要分开处理的才单列，别的是各家自己的 `server_error` / `step_failed` 这类）：
  `unique_violation`（唯一约束、主键重了）、`foreign_key_violation`（引用的行不在，或者还被别的行引用着）、`not_null_violation`、
  `check_violation`、`deadlock`（和别的事务撞上、被回滚了：整个事务重来一遍）、`lock_timeout`（锁等太久了：过一会儿再试）；
- `error_message()`：最近一次失败时数据库自己的说明（下一条语句之前有效）；它也附在错误上（std.diag 的 error_said、main 退出时打的那行）；
- `ping()`、`close()`；
- 常量 `returning`：插入后拿新行的主键要不要写 `INSERT … RETURNING`（PostgreSQL 是 true；SQLite、MySQL 看 `Exec.last_insert_id`）。
参数是 value.bsl 的 `Value`，SQL 里的占位照各家的写法（`?` / `$1`）——渲染 SQL 是上层（basalt-query 的方言）的事，契约只管跑。

**两种用法**：
- 具体的驱动（`sqlite.Db`、`postgres.Conn`、`mysql.Conn`）各有自己完整的 API（预备语句、事务的选项、TLS、文本结果……），只用一个数据库时直接用它；
- 写跟数据库无关的代码（ORM、迁移、连接池）时照契约写泛型：`fn f(conn: *$C) … where C: sql.Conn`，下面的 `all` / `one` / `exec` 就是这样写的，编译期按具体的驱动展开、没有间接调用。

    const users = try sql.all(a, &conn, "select id, name from users where age > ?", &.{sql.value_of(18)}, User);
*//

import std.core.mem;
import std.core.collections.{List};
import .value.{Value};
import .row.{decode_owned};
import .wire.{Limit};

/// execute 的结果
pub const Exec = struct {
    affected: u64 = 0, // 改了 / 删了 / 写了几行
    last_insert_id: ?i64 = null, // 自增列的新值（SQLite 的 rowid、MySQL 的 LAST_INSERT_ID）；给不出的是 null（PostgreSQL 用 RETURNING）
};

/// 驱动的连接
pub const Conn = interface {
    const Rows: type;
    const returning: bool;
    fn execute(self: *Self, text: []const u8, args: []const Value) !Exec;
    fn cursor(self: *Self, text: []const u8, args: []const Value) !Rows;
    fn command(self: *Self, text: []const u8) !void;
    fn set_limit(self: *Self, l: Limit) void;
    fn error_message(self: *const Self) []const u8;
    fn ping(self: *Self) !void;
    fn close(self: *Self) void;
};

/// 结果游标（还要有 `column(self, T: type, i: i32) !T`：泛型的方法写不进接口，decode 按名字找）
pub const Rows = interface {
    fn next(self: *Self) !bool;
    fn column_count(self: *Self) usize;
    fn column_name(self: *Self, i: usize) []const u8;
    fn deinit(self: *Self) void;
};

/// 全部结果行，解码成 Row（文本字段拷进 a）
pub fn all(a: mem.Allocator, conn: *$C, text: []const u8, args: []const Value, Row: type) ![]Row where C: Conn {
    var rows = try conn.cursor(text, args);
    defer rows.deinit();
    var out = List(Row).init(a);
    errdefer out.deinit();
    while (try rows.next()) {
        out.push(try decode_owned(a, Row, &rows));
    }
    return out.to_owned_slice();
}

/// 第一行（没有行是 null）
pub fn one(a: mem.Allocator, conn: *$C, text: []const u8, args: []const Value, Row: type) !?Row where C: Conn {
    var rows = try conn.cursor(text, args);
    defer rows.deinit();
    if (!try rows.next()) return null;
    return try decode_owned(a, Row, &rows);
}

/// 不知道形状的结果：列名和一行行的值（查询工具、导出、给模型看的）
pub const Grid = struct {
    names: []const []const u8,
    rows: []const []const Value,
    more: bool = false // 后面还有，到 most 就停了
};

/// 任意一条查询的结果，最多 most 行；名字、文本都拷进 a（用 arena：没有逐个放的）
pub fn grid(
    @arena a: mem.Allocator, conn: *$C, text: []const u8, args: []const Value, most: usize
) !Grid where C: Conn {
    var rows = try conn.cursor(text, args);
    defer rows.deinit();
    var out = List([]const Value).init(a);
    var more = false;
    while (try rows.next()) {
        if (out.len() == most) { more = true; break; }
        const row = mem.alloc(a, Value, rows.column_count());
        for *v, i in row, [0..) {
            const cell = try rows.column(Value, i as i32);
            v.* = switch (cell) { // 切片只到下一次 next 前有效
                .text => |s| .{ .text = mem.dupe(a, u8, s) },
                .bytes => |s| .{ .bytes = mem.dupe(a, u8, s) },
                else => cell,
            };
        }
        out.push(row);
    }
    const names = mem.alloc(a, []const u8, rows.column_count());
    for *n, i in names, [0..) { n.* = mem.dupe(a, u8, rows.column_name(i)); }
    return .{ .names, .rows = out.items, .more };
}

/// 没有结果行的语句
pub fn exec(conn: *$C, text: []const u8, args: []const Value) !Exec where C: Conn {
    return conn.execute(text, args);
}
