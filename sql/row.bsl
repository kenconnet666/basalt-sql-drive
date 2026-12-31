//*
一行结果怎么变成 basalt 的值（原来的 std.db，2026-12-21 并进这个仓库）：

- `decode_owned(a, Row, src)`：同 decode，文本字段拷进 a（`[]u8` / `?[]u8` 的字段也认：结果行里要改的文本，比如查询里 `s.to_lower_ascii(a)` 的值）；
  `all` / `one` 和 basalt-query 都用它；
- `decode(Row, src)`：按位置把当前一行解码成结构体——Row 的字段顺序就是 select 的列顺序，每个字段向 src 要 `column(T, i)`；
  src 是驱动自己的行 / 语句（SQLite 的 `Stmt`、PG / MySQL 的结果游标），只要有 `fn column(self, T: type, i: i32) !T`；
- 用户自己的类型靠钩子：`pub const DbType = i64;`、`pub fn from_db(x: DbType) Self`（或 `!Self`）读回来，写的一侧是 `to_db`（value.bsl 的 value_of）；枚举只写 `pub const DbType = i32;` 就按成员的数值存、读；
- `parse_text(T, cell)`：文本协议里的一个值（PostgreSQL、MySQL 给的都是文本）转成 T：bool、整数、浮点、文本 / 字节（不拷）、`?T`、带 `parse` 的类型（Date、DateTime、Uuid）。

错误统一这几个名字：`type_mismatch`（这一列的类型和字段对不上）、`out_of_range`（值放不进目标类型）、`null_value`（NULL 给了不可空的字段）、`bad_value`（文本不是这个类型的写法）。

    const Row = struct { name: []const u8, age: ?i64 };
    var row = try sql.decode(Row, &stmt);
*//

import std.core.decimal;
import .value.{is_decimal, value_of};
import std.core.fmt;
import std.core.mem;
import std.core.time;
import std.core.bytes;

/// 按位置把当前一行解码成 Row（Row 不是结构体时是一列的结果，读第 0 列）。带 `is_nested` 声明的字段（查询里嵌套投影的占位，basalt-query 的 Nested）不占列：留着默认值，由后面的子查询填
pub fn decode(Row: type, src: $S) !Row {
    if (comptime !is_row(Row)) return read_column(Row, src, 0); // 一列的结果（select p.name、聚合）：行类型就是那一列的类型
    var i: i32 = 0;
    return fill(Row, src, &i, undefined, false);
}

/// 结果行是一列一个字段的结构体，还是就一个值：日期、时刻、UUID、自己带 DbType 的类型也是结构体，但在库里是一列
pub fn is_row(T: type) bool {
    if (#type_kind(T) != .struct_ or T in .{ time.Date, time.TimeOfDay, time.DateTime, bytes.Uuid }) return false;
    return !#has_decl(T, "DbType");
}

/// 同 decode，文本（`[]const u8`、`[]u8` 和它们的可选）拷进 a：结果在游标往下走以后还有效
pub fn decode_owned(a: mem.Allocator, Row: type, src: $S) !Row {
    if (comptime !is_row(Row)) return read_owned(a, Row, src, 0);
    var i: i32 = 0;
    return fill(Row, src, &i, a, true);
}

// 按字段的次序从第 i 列起读：嵌套投影的占位（is_nested）不占列；套着的对象（没写类型的结构体，select 里的 .stats = .{ … }）按它的字段接着读；
// 别的一个字段一列。owned 时文本拷进 a（编译期分开：不拷的那份不实例化 []u8 的读法）
fn fill(Row: type, src: $S, i: *i32, a: mem.Allocator, comptime owned: bool) !Row {
    var out: Row = undefined;
    for f in #fields(Row) {
        if (#has_decl(f.type, "is_nested")) {
            #field(out, f.name) = .{};
        } else if (#is_anon(f.type)) {
            #field(out, f.name) = try fill(f.type, src, i, a, owned);
        } else {
            #field(out, f.name) = if (owned) try read_owned(a, f.type, src, i.*) else try read_column(f.type, src, i.*);
            i.* += 1;
        }
    }
    return out;
}

// 结果行占几列（同 fill 的走法）
fn width(Row: type) i32 {
    var n: i32 = 0;
    for f in #fields(Row) {
        if (#has_decl(f.type, "is_nested")) continue;
        if (#is_anon(f.type)) {
            n += width(f.type);
        } else {
            n += 1;
        }
    }
    return n;
}

/// 同 decode_keyed，文本拷进 a
pub fn decode_keyed_owned(a: mem.Allocator, Row: type, Key: type, src: $S) !Keyed(Row, Key) {
    const n: i32 = if (comptime !is_row(Row)) 1 else width(Row);
    const row = try decode_owned(a, Row, src);
    const key = try read_owned(a, Key, src, n);
    return .{ .row = row, .key = key };
}

/// 结果行、紧跟的键（外键）、再后面一列 Own（两层的嵌套投影：子行自己的主键，孙行按它拼回）
pub fn Keyed2(Row: type, Key: type, Own: type) type {
    return struct { row: Row, key: Key, own: Own };
}

/// 同 decode_keyed_owned，键后面再读一列 Own
pub fn decode_keyed2_owned(a: mem.Allocator, Row: type, Key: type, Own: type, src: $S) !Keyed2(Row, Key, Own) {
    const n: i32 = if (comptime !is_row(Row)) 1 else width(Row);
    const row = try decode_owned(a, Row, src);
    const key = try read_owned(a, Key, src, n);
    const own = try read_owned(a, Own, src, n + 1);
    return .{ .row = row, .key = key, .own = own };
}

// 文本读成 []const u8 再拷一份（拷出来的是 []u8，两种字段都能放）；别的同 read_column
fn read_owned(a: mem.Allocator, F: type, src: $S, i: i32) !F {
    if (F == []u8 or F == []const u8) return mem.dupe(a, u8, try src.column([]const u8, i));
    if (F == ?[]u8 or F == ?[]const u8) {
        const s = (try src.column(?[]const u8, i)) ?? return null;
        return mem.dupe(a, u8, s);
    }
    return read_column(F, src, i);
}

/// 读第 i 列成 F。F 是用户自己的类型时靠钩子：`pub const DbType = i64;`（库里存的是什么）、`pub fn from_db(x: DbType) F` 或 `!F`（读回来，没有失败路径的不用写 !）；
/// 写的一侧是 `pub fn to_db(self) DbType`（query.value_of 认）。可选的（?F）NULL 是 null，不进钩子
pub fn read_column(F: type, src: $S, i: i32) !F {
    if (#type_kind(F) == .optional) {
        const E = #elem(F);
        if (#has_decl(E, "DbType")) {
            const raw = (try src.column(?E.DbType, i)) ?? return null;
            return try from_db_of(E, raw);
        }
        if (#type_kind(E) == .enum_) {
            const t = (try src.column(?[]const u8, i)) ?? return null;
            return try enum_named(E, t);
        }
    } else if (#has_decl(F, "DbType")) {
        return try from_db_of(F, try src.column(F.DbType, i));
    } else if (#type_kind(F) == .enum_) {
        return try enum_named(F, try src.column([]const u8, i));
    }
    return src.column(F, i);
}

// 枚举列：文本是成员的名字；库里是不认识的值报 bad_value（不悄悄当成哪个成员）
fn enum_named(F: type, t: []const u8) !F {
    for f in #fields(F) {
        if (t == f.name) return #field(F, f.name);
    }
    return error.bad_value;
}

// from_db 返回 F 或者 !F 都认（没有失败路径的不用写 !）。枚举没写 from_db 的按成员的数值认，不认识的报 bad_value
fn from_db_of(F: type, raw: F.DbType) !F {
    if (#type_kind(F) == .enum_ and !#has_decl(F, "from_db")) {
        for f in #fields(F) { if (raw == f.value) return #field(F, f.name); }
        return error.bad_value;
    }
    if (#type_kind(#return_type(#TypeOf(F.from_db))) == .error_union) return try F.from_db(raw);
    return F.from_db(raw);
}

/// 一行解码的结果加上跟在后面的“键”列（嵌套投影时查询多选的父键 / 子查询多选的外键）
pub fn Keyed(Row: type, Key: type) type {
    return struct { row: Row, key: Key };
}

/// 同 decode，再把紧接着的一列（不算嵌套占位）读成 Key
pub fn decode_keyed(Row: type, Key: type, src: $S) !Keyed(Row, Key) {
    const n: i32 = if (comptime !is_row(Row)) 1 else width(Row);
    const row = try decode(Row, src);
    const key = try read_column(Key, src, n);
    return .{ .row = row, .key = key };
}

/// 文本协议的一个值转成 T；cell 是 null 表示 NULL
pub fn parse_text(T: type, cell: ?[]const u8) !T {
    if (T == Value) return value_in(.text, cell); // 不知道这一列的类型：文字（驱动知道的自己 value_in）
    if (#type_kind(T) == .optional) {
        const s = cell ?? return null;
        return try parse_text(#elem(T), s);
    }
    const s = cell ?? return error.null_value;
    if (#type_kind(T) == .bool) {
        if (s == "t" or s == "true" or s == "1" or s == "T" or s == "TRUE") return true;
        if (s == "f" or s == "false" or s == "0" or s == "F" or s == "FALSE") return false;
        return error.bad_value;
    } else if (#type_kind(T) == .int) {
        return fmt.parse_int(T, s, 10) catch |e| return if (e == error.overflow) error.out_of_range
            else error.bad_value;
    } else if (#type_kind(T) == .float) {
        return fmt.parse_float(T, s) catch return error.bad_value;
    } else if (comptime is_decimal(T)) {
        return decimal.parse(T, s) ?? return error.bad_value; // PG numeric、MySQL DECIMAL 的文本：精确
    } else if (T == bytes.Uuid and s.len == 16) {
        var u = bytes.Uuid.nil; // MySQL 的 BINARY(16)：原样的 16 个字节（文本的写法是 32 / 36 个字符，不会混）
        mem.copy(u.bytes[0..], s);
        return u;
    } else if (#has_method(T, "parse")) {
        return T.parse(s) catch return error.bad_value; // Date、DateTime、Uuid 这类：文本有标准写法（Uuid 大小写、带不带横线都认）
    } else {
        return s; // 文本 / 字节：指着驱动的缓冲，只到下一次读之前有效
    }
}

const FakeRow = struct {
    cells: []const ?[]const u8,

    pub fn column(self: *const FakeRow, T: type, i: i32) !T {
        return parse_text(T, self.cells[i as usize]);
    }
};

// 类型钩子：分（i64）存的金额
const Money = struct {
    cents: i64,
    pub const DbType = i64;
    pub fn from_db(x: i64) !Money {
        if (x < 0) return error.bad_value;
        return .{ .cents = x };
    }
    pub fn to_db(self: Money) i64 {
        return self.cents;
    }
};

fn decode_fails(Row: type, row: *const FakeRow) bool {
    _ = decode(Row, row) catch return true;
    return false;
}

// from_db 不会失败的写法：返回 Self、不带 !
const Celsius = struct {
    deci: i32,
    pub const DbType = i32;
    pub fn from_db(x: i32) Celsius {
        return .{ .deci = x };
    }
    pub fn to_db(self: Celsius) i32 {
        return self.deci;
    }
};

test "类型钩子：from_db 返回 Self（不带 !）也行" {
    const Row = struct { t: Celsius, u: ?Celsius };
    const row = FakeRow{ .cells = &.{ "215", null } };
    const r = try decode(Row, &row);
    try #expect(r.t.deci == 215 and r.u == null);
}

test "类型钩子：DbType + from_db 读回来；可选的 NULL 是 null；from_db 报错原样出来" {
    const Row = struct { name: []const u8, price: Money, off: ?Money, note: ?Money };
    const row = FakeRow{ .cells = &.{ "tea", "1250", "300", null } };
    const r = try decode(Row, &row);
    try #expect(r.name == "tea" and r.price.cents == 1250 and r.off.!.cents == 300 and r.note == null);
    const bad = FakeRow{ .cells = &.{ "x", "-5", null, null } };
    try #expect(decode_fails(Row, &bad));
    const one = FakeRow{ .cells = &.{"777"} };
    try #expect((try decode(Money, &one)).cents == 777); // 一列的结果
}

test "文本值转类型" {
    try #expect((try parse_text(i32, "-42")) == -42);
    try #expect((try parse_text(u8, "255")) == 255);
    try #expect((try parse_text(f64, "2.5")) == 2.5);
    try #expect((try parse_text(bool, "t")) and !(try parse_text(bool, "0")));
    try #expect((try parse_text([]const u8, "abc")) == "abc");
    try #expect((try parse_text(?i64, null)) == null);
    try #expect((try parse_text(?i64, "7")).! == 7);
}

fn err_of(T: type, cell: ?[]const u8) ?anyerror {
    _ = parse_text(T, cell) catch |e| return e;
    return null;
}

test "文本值转类型的错误" {
    try #expect(err_of(u8, "256").! == error.out_of_range);
    try #expect(err_of(i32, "x1").! == error.bad_value);
    try #expect(err_of(i32, null).! == error.null_value);
    try #expect(err_of(bool, "maybe").! == error.bad_value);
}

test "按位置解码一行" {
    const Row = struct { name: []const u8, age: ?i64, ok: bool };
    const cells = [_]?[]const u8{ "ada", null, "t" };
    const src = FakeRow{ .cells = cells[0..] };
    const r = try decode(Row, &src);
    try #expect(r.name == "ada" and r.age == null and r.ok);
}

test "文本值转 Date / DateTime / Uuid（有 parse 的类型）" {
    const d = try parse_text(time.Date, "2024-05-06");
    try #expect(d.year == 2024 and d.month == 5 and d.day == 6);
    const t = try parse_text(time.DateTime, "2026-12-20 10:00:00+00");
    try #expect(t.hour == 10 and t.offset == 0);
    const u = try parse_text(bytes.Uuid, "550e8400-e29b-41d4-a716-446655440000");
    try #expect(u.version() == 4);
    try #expect(u.eq(try parse_text(bytes.Uuid, "550E8400-E29B-41D4-A716-446655440000"))); // 大写的文本
    const raw = u.bytes;
    try #expect(u.eq(try parse_text(bytes.Uuid, raw[0..]))); // BINARY(16)：16 个字节
    try #expect(fails_uuid(parse_text(bytes.Uuid, "not-a-uuid")) and fails_uuid(parse_text(bytes.Uuid, raw[0..8])));
    const none = try parse_text(?time.Date, null);
    try #expect(none == null);
}

const NestedStub = struct {
    items: []const i64 = &.{},
    pub const is_nested = true;
};

test "decode 跳过嵌套占位、decode_keyed 读后面的键列" {
    const Row = struct { name: []const u8, kids: NestedStub, age: i64 };
    const cells = [_]?[]const u8{ "ada", "36", "7" };
    const src = FakeRow{ .cells = cells[0..] };
    const r = try decode(Row, &src);
    try #expect(r.name == "ada" and r.age == 36 and r.kids.items.len == 0);
    const k = try decode_keyed(Row, i64, &src);
    try #expect(k.row.age == 36 and k.key == 7);
}

test "decode：Row 不是结构体时读第 0 列" {
    const cells = [_]?[]const u8{ "42", "x" };
    const src = FakeRow{ .cells = cells[0..] };
    try #expect((try decode(i64, &src)) == 42);
    const k = try decode_keyed(i64, []const u8, &src);
    try #expect(k.row == 42 and k.key == "x");
}

fn fails_uuid(r: $R) bool {
    _ = r catch return true;
    return false;
}

const Rank = enum(i32) {
    low = 1, high = 9,

    pub const DbType = i32;
};

test "枚举写了 DbType：按成员的数值存、读；不认识的数报错；没写的还是成员名" {
    const none: ?Rank = null;
    try #expect(value_of(Rank.high).int == 9 and value_of(none) == .null_);
    try #expect(try from_db_of(Rank, 1) == .low);
    if (from_db_of(Rank, 2)) |_| try #expect(false) else |e| try #expect(e == error.bad_value);
    const Plain = enum(i32) { low = 1 };
    try #expect(value_of(Plain.low).text == "low");
}
