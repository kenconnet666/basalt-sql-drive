//*
连接串（参照 pgx 的 ParseConfig、libpq 的 URI）：postgres://用户:密码@主机:端口/库?sslmode=require&statement_cache=0

    var c = try pg.connect_url(a, io.blocking(), "postgres://ann:p%40ss@db.internal:5433/app?sslmode=require");
    // 或者自己解析：const t = try pg.parse_url(arena, text); 再查地址、Conn.connect(a, io, addr, t.options)

用户名、密码、库名里的 %XX 解开；端口默认 5432，主机默认 localhost。查询参数认：
  sslmode=disable | require | verify-full   （require 和 verify-full 都走 TLS：host 取连接串的主机；verify-full 用系统根证书验证书，require 也验——不做“只加密不验证”）
  statement_cache=N                         （语句缓存条数，0 关掉；默认 64）
不认识的参数是 error.unknown_parameter（写错了不要悄悄不生效）。parse 的字符串从 a 分配（用 arena）。
*//

import std.core.mem;
import std.core.testing;
import std.core.text.url;
import std.io;
import .conn.{Conn, Options, TlsOptions};

pub const Target = struct {
    host: []const u8, // 主机名或 IP：经 io.lookup 解成地址（connect_url 做）
    port: u16,
    options: Options,
};

fn count_of(s: []const u8) !u32 {
    if (s.len == 0 or s.len > 9) return error.bad_parameter;
    var n: u32 = 0;
    for ch in s {
        if (ch < '0' or ch > '9') return error.bad_parameter;
        n = n * 10 + (ch - '0') as u32;
    }
    return n;
}

// 按连接串连上：解析、查主机的地址（DNS、hosts），按系统给的顺序一个个试，第一个连上的就是。
// 连接串解出来的字符串只在握手时用，放在临时的 arena 里，返回前就放了
pub fn connect_url(a: mem.Allocator, stream_io: io.Io, text: []const u8) !Conn {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const t = try parse(arena.allocator(), text);
    const addrs = try io.lookup(stream_io, arena.allocator(), t.host, t.port);
    var last: anyerror = error.address_not_available;
    for addr in addrs {
        return Conn.connect(a, stream_io, addr, t.options) catch |e| {
            last = e;
            continue;
        };
    }
    return last;
}

pub fn parse(a: mem.Allocator, text: []const u8) !Target {
    const u = try url.parse(text);
    if (!(u.scheme == "postgres" or u.scheme == "postgresql")) return error.not_a_postgres_url;
    var opts = Options{ .user = try url.decode(a, u.user), .password = try url.decode(a, u.password) };
    if (u.path.len > 1) opts.database = try url.decode(a, u.path[1..]);
    const host = if (u.host.len == 0) "localhost" else u.host;
    var it = url.params(u.query);
    while (it.next()) |p| {
        const key = p.key;
        const val = try url.decode_query(a, p.value);
        if (key == "sslmode") {
            if (val == "disable") {
                opts.tls = null;
            } else if (val == "require" or val == "verify-full") {
                opts.tls = .{ .host = host };
            } else {
                return error.unsupported_sslmode;
            }
        } else if (key == "statement_cache") {
            opts.statement_cache = try count_of(val);
        } else {
            return error.unknown_parameter;
        }
    }
    return .{ .host = host, .port = u.port ?? 5432, .options = opts };
}

test "连接串：各段、百分号编码的密码、默认端口和主机、sslmode、statement_cache" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parse(a, "postgres://ann:p%40ss@db.internal:5433/app?sslmode=require&statement_cache=8");
    try #expect(t.host == "db.internal" and t.port == 5433 and t.options.user == "ann" and t.options.password == "p@ss");
    try #expect(t.options.database == "app" and t.options.tls != null and t.options.statement_cache == 8);
    const d = try parse(a, "postgresql://root@/");
    try #expect(d.host == "localhost" and d.port == 5432 and d.options.database == "" and d.options.tls == null);
    try #expect(fails(a, "mysql://x@h/db"));
    try #expect(fails(a, "postgres://h/db?bogus=1"));
    try #expect(fails(a, "postgres://h/db?sslmode=prefer"));
    try #expect(fails(a, "postgres://h/db?statement_cache=x"));
}

fn fails(a: mem.Allocator, s: []const u8) bool {
    _ = parse(a, s) catch return true;
    return false;
}
