//*
交给驱动的参数值，和结果里文本的拷贝。

- `Value`：一个参数（NULL、整数、浮点、文本、二进制、布尔、日期、日期时间、UUID、十进制）；ORM（basalt-query）渲染出的 SQL 带的参数就是它，驱动按自己的协议绑
  （SQLite 按类型绑，PostgreSQL / MySQL 走文本：`texts`）；
- `value_of(v)`：basalt 的值转成 Value，用户自己的类型走写的一侧的钩子 `to_db`（读的一侧在 row.bsl）；
- `own(a, Row, row)`：驱动给的文本 / 字节切片只到下一次取行或者结果放掉前有效，把一行里的这类字段拷进 a。
*//

import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.core.bytes;
import std.core.testing;

pub const Value = union(enum) {
    null_: void,
    int: i64,
    float: f64,
    text: []const u8,
    bytes: []const u8, // 二进制（ORM 的 @Column(.{ .store = .bytes })）：SQLite 绑 BLOB，PostgreSQL 写成 \x 十六进制（文本协议里不能有 0 字节），MySQL 原样送
    boolean: bool,
    date: time.Date, // 日期、日期时间、UUID：驱动按自己的写法绑（SQLite 是 ISO 文本，PG / MySQL 走文本协议）
    datetime: time.DateTime,
    uuid: bytes.Uuid,
    dec: d128, // 十进制（d64 / d128）：驱动按文本送（PG numeric、MySQL DECIMAL 精确；SQLite 存成文本）
    many: Many, // 一串值（ORM 的查询里 x in 切片）：渲染 SQL 时展开成几个占位符，驱动不收它
};

/// 一串值的视图：不拷，指着调用的人的切片（只在那条语句执行完以前有效），at 按元素的类型转成 Value
pub const Many = struct {
    ptr: *const anyopaque,
    len: usize,
    at: *const fn (*const anyopaque, usize) Value,

    pub fn get(self: Many, i: usize) Value {
        return self.at(self.ptr, i);
    }
};

fn ManyOf(T: type) type {
    return struct {
        fn at(p: *const anyopaque, i: usize) Value {
            const s = p as [*]const T;
            return value_of(s[i]);
        }
    };
}

/// basalt 的值 → Value。`?T` 的 null 是 NULL；有 `DbType` 的用户类型先 `to_db()`；枚举是成员名的文本
pub fn value_of(v: $T) Value {
    const k = #type_kind(T);
    if (k == .optional) {
        if (v) |x| return value_of(x);
        return .null_;
    }
    if (#has_decl(T, "DbType")) return value_of(v.to_db());
    if (k == .int) return .{ .int = v as i64 };
    if (k == .float) return .{ .float = v as f64 };
    if (k == .bool) return .{ .boolean = v };
    if (k == .enum_) return .{ .text = #tag_name(v) }; // 枚举存成成员的名字（文本）：读得懂，成员换了次序也不乱
    if (comptime is_decimal(T)) return .{ .dec = v as d128 };
    if (T == time.Date) return .{ .date = v };
    if (T == time.DateTime) return .{ .datetime = v };
    if (T == bytes.Uuid) return .{ .uuid = v };
    if (k == .slice and T != []const u8 and T != []u8) { // 别的元素的切片：一串值（x in ids）
        const E = #elem(T);
        return .{ .many = .{ .ptr = v.ptr as *const anyopaque, .len = v.len, .at = ManyOf(E).at } };
    }
    return .{ .text = v };
}

/// T 是不是十进制（d64 … d512；#type_kind 没有单独的一类）
pub fn is_decimal(T: type) bool {
    return T == d64 or T == d128 or T == d256 or T == d512;
}

/// 文本协议怎么写布尔（PostgreSQL 是 t / f，MySQL 是 1 / 0）；plain_datetime：日期时间写成不带时区的 UTC（MySQL 的 DATETIME 不认 Z、偏移）；
/// hex_bytes：二进制写成 \x 加十六进制（PostgreSQL 的 bytea 的文本写法）
pub const BoolText = struct { yes: []const u8, no: []const u8, plain_datetime: bool = false, hex_bytes: bool = false };

/// 二进制写成 PostgreSQL 的 bytea 文本：\x 加小写十六进制
pub fn hex_text(a: mem.Allocator, x: []const u8) []const u8 {
    const out = mem.alloc(a, u8, 2 + x.len * 2);
    out[0] = '\\';
    out[1] = 'x';
    _ = bytes.hex.encode(out[2..], x);
    return out;
}

/// 日期时间写成不带时区的 UTC：2026-03-04 05:06:07（MySQL 的 DATETIME 没有时区，约定存 UTC）
pub fn plain_utc(a: mem.Allocator, x: time.DateTime) []const u8 {
    const u = x.in_offset(0);
    return fmt.alloc_print(a, $"{u.year:04}-{u.month:02}-{u.day:02} {u.hour:02}:{u.minute:02}:{u.second:02}");
}

/// 参数都写成文本（拷进 a；NULL 是 null）：文本协议的驱动（PostgreSQL 的扩展查询、MySQL 的预备语句按文本送）用
pub fn texts(a: mem.Allocator, args: []const Value, b: BoolText) []const ?[]const u8 {
    const out = mem.alloc(a, ?[]const u8, args.len);
    for v, i in args, [0..) {
        out[i] = switch (v) {
            .null_ => null,
            .int => |x| fmt.alloc_print(a, $"{x}"),
            .float => |x| fmt.alloc_print(a, $"{x}"),
            .text => |x| mem.dupe(a, u8, x),
            .bytes => |x| if (b.hex_bytes) hex_text(a, x) else mem.dupe(a, u8, x),
            .boolean => |x| mem.dupe(a, u8, if (x) b.yes else b.no),
            .date => |x| fmt.alloc_print(a, $"{x}"),
            .datetime => |x| if (b.plain_datetime) plain_utc(a, x) else fmt.alloc_print(a, $"{x}"),
            .uuid => |x| fmt.alloc_print(a, $"{x}"),
            .dec => |x| fmt.alloc_print(a, $"{x}"),
            .many => #panic("sql: a list value only goes into IN (…); the ORM expands it"),
        };
    }
    return out;
}

/// 一行里指着驱动缓冲的文本字段（[]const u8、?[]const u8）拷进 a；Row 不是结构体时是一列的结果
pub fn own(a: mem.Allocator, Row: type, row: Row) Row {
    if (Row == []const u8) return mem.dupe(a, u8, row);
    if (Row == ?[]const u8) return if (row) |s| mem.dupe(a, u8, s) else null;
    if (#type_kind(Row) != .struct_) return row;
    var out = row;
    for f in #fields(Row) {
        if (f.type == []const u8) {
            #field(out, f.name) = mem.dupe(a, u8, #field(row, f.name));
        } else if (f.type == ?[]const u8) {
            if (#field(row, f.name)) |s| #field(out, f.name) = mem.dupe(a, u8, s);
        }
    }
    return out;
}

// 类型钩子：分存的金额
const Money = struct {
    cents: i64,
    pub const DbType = i64;
    pub fn to_db(self: Money) i64 {
        return self.cents;
    }
};

test "value_of：基本类型、可选、类型钩子" {
    try #expect(value_of(3 as i32).int == 3 and value_of(true).boolean and value_of("x").text == "x");
    const none: ?i64 = null;
    try #expect(value_of(none) == .null_);
    try #expect(value_of(Money{ .cents = 150 }).int == 150);
}

test "texts：按协议写布尔、NULL 是 null" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const t = texts(arena.allocator(), &.{ Value{ .int = 7 }, Value{ .boolean = true }, Value.null_, Value{ .text = "a" } }, .{ .yes = "t", .no = "f" });
    try #expect(t[0].! == "7" and t[1].! == "t" and t[2] == null and t[3].! == "a");
}
