//*
连接串（同 MySQL Connector 的 URI、sqlx 的写法）：mysql://用户:密码@主机:端口/库?ssl-mode=required&statement_cache=0

    var c = try mysql.connect_url(a, io.blocking(), "mysql://ann:p%40ss@db.internal:3307/app?ssl-mode=required");
    // 或者自己解析：const t = try mysql.parse_url(arena, text); 再查地址、Conn.connect(a, io, addr, t.options)

用户名、密码、库名、参数值里的 %XX 解开；端口默认 3306，主机默认 localhost。查询参数认：
  ssl-mode=disabled | required | verify_ca | verify_identity   （不分大小写；后三个都走 TLS、都验证书：host 取连接串的主机，
                                                                用系统根证书——不做“只加密不验证”）
  statement_cache=N                                            （语句缓存条数，0 关掉；默认 64）
不认识的参数是 error.unknown_parameter（写错了不要悄悄不生效）。parse 的字符串从 a 分配（用 arena）。
*//

import std.core.mem;
import std.core.testing;
import std.core.text.url;
import std.core.text.ascii;
import std.io;
import .conn.{Conn, Options};

pub const Target = struct {
    host: []const u8, // 主机名或 IP：经 io.lookup 解成地址（connect_url 做）
    port: u16,
    options: Options,
};

pub fn parse(a: mem.Allocator, text: []const u8) !Target {
    const u = try url.parse(text);
    if (u.scheme != "mysql") return error.not_a_mysql_url;
    var opts = Options{ .user = try url.decode(a, u.user), .password = try url.decode(a, u.password) };
    if (u.path.len > 1) opts.database = try url.decode(a, u.path[1..]);
    const host = if (u.host.len == 0) "localhost" else u.host;
    var it = url.params(u.query);
    while (it.next()) |p| {
        const val = try url.decode_query(a, p.value);
        if (p.key == "ssl-mode") {
            if (ascii.eql_ignore_case(val, "disabled")) {
                opts.tls = null;
            } else if (ascii.eql_ignore_case(val, "required") or ascii.eql_ignore_case(val, "verify_ca") or ascii.eql_ignore_case(val, "verify_identity")) {
                opts.tls = .{ .host = host };
            } else {
                return error.unsupported_ssl_mode;
            }
        } else if (p.key == "statement_cache") {
            opts.statement_cache = try count_of(val);
        } else {
            return error.unknown_parameter;
        }
    }
    return .{ .host = host, .port = u.port ?? 3306, .options = opts };
}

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

test "连接串：各段、百分号编码的密码、默认端口和主机、ssl-mode、statement_cache" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parse(a, "mysql://ann:p%40ss@db.internal:3307/app?ssl-mode=REQUIRED&statement_cache=8");
    try #expect(t.host == "db.internal" and t.port == 3307 and t.options.user == "ann" and t.options.password == "p@ss");
    try #expect(t.options.database == "app" and t.options.tls != null and t.options.statement_cache == 8);
    const d = try parse(a, "mysql://root@/");
    try #expect(d.host == "localhost" and d.port == 3306 and d.options.database == "" and d.options.tls == null);
    try #expect(fails(a, "postgres://x@h/db"));
    try #expect(fails(a, "mysql://h/db?bogus=1"));
    try #expect(fails(a, "mysql://h/db?ssl-mode=preferred"));
    try #expect(fails(a, "mysql://h/db?statement_cache=x"));
}

fn fails(a: mem.Allocator, s: []const u8) bool {
    _ = parse(a, s) catch return true;
    return false;
}
