// 连真的 PostgreSQL（WSL 里的容器：127.0.0.1:55432，用户 / 密码 / 库都是 basalt；没有就跳过）。
import std.core.testing;
import std.io;
import std.tls;
import sql as db;
import std.core.time;
import std.thread;
import std.core.collections.{List};
import std.core.mem;
import .protocol.{array_text};

fn open() ?Conn {
    return Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch null;
}

test "简单查询" {
    var c = open() ?? return;
    defer c.close();
    var r = try c.query("select 1 as one, 'x' as s, null as n");
    defer r.deinit();
    try #expect(r.ncols == 3 and r.rows() == 1);
    try #expect(r.get(0, 0).! == "1");
    try #expect(r.get(0, 1).! == "x");
    try #expect(r.get(0, 2) == null);
    try #expect(r.names.items[1] == "s");
}

test "ping 和连接串：空查询回 ReadyForQuery，connect_url 查 localhost 连上" {
    var c = open() ?? return;
    defer c.close();
    try c.ping();
    try c.ping();
    var u = connect_url(
        testing.allocator(), io.blocking(), "postgres://basalt:basalt@localhost:55432/basalt?statement_cache=4"
    ) catch return;
    defer u.close();
    try u.ping();
    var r = try u.query("select current_database()");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "basalt");
}

test "被拒绝的语句：违反哪种约束分开报（三个驱动一样）" {
    var c = open() ?? return;
    defer c.close();
    try c.command("drop table if exists rejected_kids");
    try c.command("drop table if exists rejected");
    try c.command("create table rejected(id int primary key, name varchar(20) not null unique, n int check (n > 0))");
    try c.command("create table rejected_kids(pid int, foreign key (pid) references rejected(id))");
    try c.command("insert into rejected values (1, 'ada', 1)");
    try #expect_error(error.unique_violation, c.command("insert into rejected values (2, 'ada', 1)"));
    try #expect_error(error.not_null_violation, c.command("insert into rejected values (2, null, 1)"));
    try #expect_error(error.check_violation, c.command("insert into rejected values (2, 'bob', 0)"));
    try #expect_error(error.foreign_key_violation, c.command("insert into rejected_kids values (9)"));
    try c.command("drop table rejected_kids");
    try c.command("drop table rejected");
}

test "服务器的错误" {
    var c = open() ?? return;
    defer c.close();
    var bad = c.query("select * from no_such_table") catch |e| {
        try #expect(e == error.server_error);
        try #expect(c.last_code[0..] == "42P01");
        return;
    };
    bad.deinit();
    try #expect(false);
}

test "连得上（本机有容器时）" {
    var c = open() ?? {
        io.println("skip: no PostgreSQL on 127.0.0.1:55432");
        return;
    };
    defer c.close();
    try #expect(c.pid != 0);
    io.println($"connected, backend pid {c.pid}");
}

test "解码成结构体" {
    var c = open() ?? return;
    defer c.close();
    var r = try c.query("select 'ada' as name, 36 as age, null as score, true as ok");
    defer r.deinit();
    const Row = struct { name: []const u8, age: i64, score: ?f64, ok: bool };
    const row = try r.decode(Row, 0);
    try #expect(row.name == "ada" and row.age == 36 and row.score == null and row.ok);
}

test "带参数的查询（扩展协议）" {
    var c = open() ?? return;
    defer c.close();
    const none: ?i32 = null;
    var r = try c.query_args("select $1::int8 + $2::int8 as sum, $3::text as s, $4::int4 as n, $5::bool as b", .{
        40 as i64, 2 as i64, "it's", none, true
    });
    defer r.deinit();
    const Row = struct { sum: i64, s: []const u8, n: ?i32, b: bool };
    const row = try r.decode(Row, 0);
    try #expect(row.sum == 42 and row.s == "it's" and row.n == null and row.b);
}

test "参数里的坏东西不会变成 SQL" {
    var c = open() ?? return;
    defer c.close();
    var r = try c.query_args("select $1::text", .{"'; drop table x; --"});
    defer r.deinit();
    try #expect(r.get(0, 0).! == "'; drop table x; --");
}

// TLS：服务器是 WSL 里启用 SSL 的容器（127.0.0.1:55433，自签证书 tests/server.crt，只有公开的证书、没有私钥；没有这个容器就跳过）
test "TLS：SSLRequest 升级、自签证书当根、查询" {
    const crt = #embed_file("tests/server.crt");
    var store = tls.RootStore.init(testing.allocator());
    defer store.deinit();
    _ = store.add_pem(crt);
    const roots = store.roots();
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55433), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .tls = .{ .host = "localhost", .roots = &roots }
    }) catch |e| {
        io.println($"skip: TLS server on 127.0.0.1:55433 not usable ({#error_name(e)})");
        return;
    };
    defer c.close();
    io.println("TLS connected");
    var r = try c.query("select ssl from pg_stat_ssl where pid = pg_backend_pid()");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "t");
}

test "TLS：证书不认识（根里没有它）时握手失败，不是悄悄降级" {
    var store = tls.RootStore.init(testing.allocator());
    defer store.deinit();
    const roots = store.roots(); // 空的根
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55433), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .tls = .{ .host = "localhost", .roots = &roots }
    }) catch |e| {
        io.println($"rejected as expected: {#error_name(e)}");
        return;
    };
    c.close();
    try #expect(false);
}

// md5 认证：测试容器里有个 md5user（密码 md5-Secret，pg_hba 对它要 md5）；没有这个用户就跳过
test "md5 认证：登录成功、错密码被拒" {
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "md5user",
        .password = "md5-Secret",
        .database = "basalt"
    }) catch |e| {
        io.println($"skip: md5user login failed ({#error_name(e)})");
        return;
    };
    defer c.close();
    var r = try c.query("select current_user");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "md5user");
    var bad = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "md5user",
        .password = "nope",
        .database = "basalt"
    }) catch return;
    bad.close();
    try #expect(false);
}

fn open_with(opts_cache: u32) ?Conn {
    return Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .statement_cache = opts_cache
    }) catch null;
}

fn fails(c: *Conn, sql: []const u8, n: i64) bool {
    var r = c.query_args(sql, .{n}) catch return true;
    r.deinit();
    return false;
}

fn one(c: *Conn, sql: []const u8, n: i64) !i64 {
    var r = try c.query_args(sql, .{n});
    defer r.deinit();
    return db.parse_text(i64, r.get(0, 0));
}

test "语句缓存：同样的 SQL 只缓存一条、参数不串；满了淘汰、出错的语句被忘掉后还能用" {
    var c = open_with(2) ?? return;
    defer c.close();
    for k in [0..5) {
        const i = k as i64;
        try #expect((try one(&c, "select $1::int8 + 1", i)) == i + 1);
    }
    try #expect(c.cache.items.len == 1);
    // 第二、第三条：容量 2，第三条把最久没用的淘汰（Close 排队，下一条带参数的查询顺带发）
    try #expect((try one(&c, "select $1::int8 * 2", 5)) == 10);
    try #expect((try one(&c, "select $1::int8 * 3", 5)) == 15);
    try #expect(c.cache.items.len == 2);
    try #expect((try one(&c, "select $1::int8 + 1", 41)) == 42); // 被淘汰过的再来：重新 Parse
    // 出错：类型对不上；之后同一条语句（重新 Parse）要能继续用
    try #expect(fails(&c, "select $1::int8 / 0", 1));
    try #expect((try one(&c, "select $1::int8 * 3", 6)) == 18);
}

test "语句缓存：statement_cache = 0 不缓存" {
    var c = open_with(0) ?? return;
    defer c.close();
    for k in [0..3) {
        const i = k as i64;
        try #expect((try one(&c, "select $1::int8 + 1", i)) == i + 1);
    }
    try #expect(c.cache.items.len == 0);
}

const Sleeper = struct {
    conn: *Conn,
    failed_with: [5]u8 = .{ '0', '0', '0', '0', '0' },
    finished: bool = false,
};

fn run_sleep(s: *Sleeper) void {
    var r = s.conn.query("select pg_sleep(10)") catch {
        s.failed_with = s.conn.last_code;
        s.finished = true;
        return;
    };
    r.deinit();
    s.finished = true;
}

test "取消：别的线程拿 cancel_token 发 CancelRequest，正在跑的查询报 57014" {
    var c = open() ?? return;
    defer c.close();
    var s = Sleeper{ .conn = &c };
    const started = time.Instant.now();
    var t = try thread.spawn(testing.allocator(), .{}, run_sleep, .{&s});
    thread.sleep(time.Duration.from_ms(300)); // 让查询先发出去
    try c.cancel_token().cancel(testing.allocator(), io.blocking());
    t.join();
    try #expect(s.finished and s.failed_with[0] == '5' and s.failed_with[1] == '7' and s.failed_with[4] == '4'); // 57014
    try #expect(started.elapsed().ms() < 5000); // 没等满 10 秒
    var r = try c.query("select 1"); // 连接还能用
    r.deinit();
}

test "语句超时：statement_timeout_ms 进启动消息，超时的语句报 57014，application_name 服务器看得到" {
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(55432), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .statement_timeout_ms = 200,
        .application_name = "basalt-test"
    }) catch return;
    defer c.close();
    var s = try c.query("show statement_timeout");
    defer s.deinit();
    try #expect(s.get(0, 0).! == "200ms");
    var n = try c.query("select current_setting('application_name')");
    defer n.deinit();
    try #expect(n.get(0, 0).! == "basalt-test");
    const started = time.Instant.now();
    var r = c.query("select pg_sleep(5)") catch {
        try #expect(c.last_code[0] == '5' and c.last_code[1] == '7' and c.last_code[4] == '4'); // 57014
        try #expect(started.elapsed().ms() < 3000);
        return;
    };
    r.deinit();
    try #expect(false); // 应该超时
}

test "流式读行：一行一行从连接上读；中途出错照样收尾报 server_error；没读完就 deinit 也能接着发下一条" {
    var c = open() ?? return;
    defer c.close();
    try stream_all(&c);
    try #expect(try stream_fails_midway(&c));
    try stream_partly(&c);
    var r = try c.query("select 42"); // 连接还能用
    defer r.deinit();
    try #expect(r.get(0, 0).! == "42");
}

fn stream_all(c: *Conn) !void {
    var s = try c.stream_params("select g, 'r' || g from generate_series(1, $1::int) g", &.{"10000"});
    defer s.deinit();
    var n: i64 = 0;
    var sum: i64 = 0;
    while (try s.next()) {
        n += 1;
        sum += try s.column(i64, 0);
        if (n == 10000) try #expect((try s.column([]const u8, 1)) == "r10000");
    }
    try #expect(n == 10000 and sum == 50005000 and s.affected == 10000);
}

// 第 5000 行除以 0：前面的行照给，最后报错（true）
fn stream_fails_midway(c: *Conn) !bool {
    var s = try c.stream_params("select 1 / (5000 - g) from generate_series(1, 10000) g", &.{});
    defer s.deinit();
    while (true) {
        const more = s.next() catch return true;
        if (!more) return false;
    }
}

// 只读三行就不要了：deinit 把剩下的读掉
fn stream_partly(c: *Conn) !void {
    var s = try c.stream_params("select g from generate_series(1, 1000) g", &.{});
    defer s.deinit();
    for _ in [0..3) { _ = try s.next(); }
}

test "LISTEN / NOTIFY：查询中途到的通知先收着；wait_notification 等下一条；UNLISTEN 以后不再收" {
    var l = open() ?? return;
    defer l.close();
    var s = open() ?? return;
    defer s.close();
    try l.listen("basalt chan");
    try s.notify("basalt chan", "one");
    try s.notify("basalt chan", "two");
    var r = try l.query("select 1"); // 通知夹在这条查询的回复前后
    r.deinit();
    try expect_note(&l, "one");
    try expect_note(&l, "two");
    try #expect(l.take_notification() == null);
    try l.unlisten("*");
    try s.notify("basalt chan", "three");
    var r2 = try l.query("select 1");
    r2.deinit();
    try #expect(l.take_notification() == null);
}

fn expect_note(c: *Conn, payload: []const u8) !void {
    var n = try c.wait_notification();
    defer n.deinit(c.a);
    try #expect(n.channel == "basalt chan" and n.payload == payload and n.pid != 0);
}

test "COPY：copy_in 按行导入给行数、abort 一行都不进；copy_out 一行一行导出；query 里写 COPY FROM STDIN 不会卡住" {
    var c = open() ?? return;
    defer c.close();
    try run(&c, "drop table if exists copy_t; create table copy_t (id int, name text)");
    defer run(&c, "drop table copy_t") catch {};
    try copy_rows(&c);
    try copy_aborted(&c);
    try #expect(try count_rows(&c) == 3);
    try copy_back(&c);
    if (c.query("copy copy_t from stdin")) |r| {
        var r2 = r;
        r2.deinit();
        try #expect(false);
    } else |e| try #expect(e == error.server_error);
    try #expect(try count_rows(&c) == 3); // 连接还能用
}

fn run(c: *Conn, sql: []const u8) !void {
    var r = try c.query(sql);
    r.deinit();
}

fn count_rows(c: *Conn) !i64 {
    var r = try c.query("select count(*) from copy_t");
    defer r.deinit();
    return db.parse_text(i64, r.get(0, 0));
}

fn copy_rows(c: *Conn) !void {
    var w = try c.copy_in("copy copy_t (id, name) from stdin");
    try w.write("1\tone\n2\tt");
    try w.write("wo\n3\t\\N\n"); // 半行接着写；\N 是 NULL
    try #expect(try w.finish() == 3);
}

fn copy_aborted(c: *Conn) !void {
    var w = try c.copy_in("copy copy_t from stdin");
    try w.write("9\tnine\n");
    try w.abort("changed my mind");
}

fn copy_back(c: *Conn) !void {
    var o = try c.copy_out("copy (select id, name from copy_t order by id) to stdout with (format csv)");
    defer o.deinit();
    var all = List(u8).init(c.a);
    defer all.deinit();
    while (try o.next()) |chunk| all.append_slice(chunk);
    try #expect(all.items == "1,one\n2,two\n3,\n" and o.rows == 3);
}

test "数组参数：array_text 写成数组字面量当文本参数传，any($1::int8[])、unnest 读回来一样" {
    var c = open() ?? return;
    defer c.close();
    const a = c.a;
    const ids = array_text(a, &[_]i64{ 3, 5, 8 });
    defer mem.free(a, ids);
    var r = try c.query_params("select count(*) from generate_series(1, 10) g where g = any($1::int8[])", &.{ids});
    defer r.deinit();
    try #expect(r.get(0, 0).! == "3");
    const names = array_text(a, &[_]?[]const u8{ "a,b", "q\"t", null });
    defer mem.free(a, names);
    var s = try c.query_params(
        "select string_agg(coalesce(x, '<null>'), '|' order by o) from unnest($1::text[]) with ordinality u(x, o)",
        &.{names}
    );
    defer s.deinit();
    try #expect(s.get(0, 0).! == "a,b|q\"t|<null>");
}

test "bytea：参数写成 \\x 十六进制（带 0 字节）；一次收齐的结果和流里读回来都是原来的字节" {
    var c = open() ?? return;
    defer c.close();
    const a = c.a;
    const raw = [_]u8{ 0, 1, 254, 255, 0 };
    const p = db.hex_text(a, raw[0..]);
    defer mem.free(a, p);
    try #expect(p == "\\x0001feff00");
    var r = try c.query_params("select $1::bytea, length($1::bytea), ''::bytea, null::bytea", &.{p});
    defer r.deinit();
    try #expect(r.get(0, 0).! == raw[0..] and r.get(0, 1).! == "5" and r.get(0, 2).!.len == 0 and r.get(0, 3) == null);
    var st = try c.stream_params("select $1::bytea, 'x'::text, $1::bytea", &.{p});
    defer st.deinit();
    try #expect(try st.next());
    try #expect((try st.column([]const u8, 0)) == raw[0..]
        and (try st.column([]const u8, 1)) == "x"
        and (try st.column([]const u8, 2)) == raw[0..]);
    try #expect(!(try st.next()));
}

fn stop_soon(c: *db.Canceler) void {
    thread.sleep(time.Duration.from_ms(200));
    c.cancel();
}

// 两种停法报什么、多快停、停完连接照常能用；已经取消的不发
fn check_limits(c: *Conn, slow: []const u8) !void {
    const started = time.Instant.now();
    c.set_limit(.{ .within_ms = 200 });
    if (db.all(testing.allocator(), c, slow, &.{}, ?i64)) |_| try #expect(false)
    else |e| try #expect(e == error.timed_out);
    var stop = db.Canceler{};
    c.set_limit(.{ .canceler = &stop });
    var t = try thread.spawn(testing.allocator(), .{}, stop_soon, .{&stop});
    const r = c.execute(slow, &.{});
    t.join();
    if (r) |_| try #expect(false) else |e| try #expect(e == error.canceled);
    if (c.execute("select 1", &.{})) |_| try #expect(false) else |e| try #expect(e == error.canceled);
    try c.command("select 1"); // 控制语句不受限制
    try #expect(started.elapsed().ms() < 5000);
    c.set_limit(.{ .within_ms = 60000 });
    const got = try db.all(testing.allocator(), c, "select 1", &.{}, i64);
    defer mem.free(testing.allocator(), got);
    try #expect(got[0] == 1);
}

test "限时、取消（set_limit）：语句在服务器上停下、报 timed_out / canceled，连接照常能用" {
    var c = open() ?? return;
    defer c.close();
    try check_limits(&c, "select pg_sleep(10)");
}

fn notify_soon(s: *Conn) void {
    thread.sleep(time.Duration.from_ms(200));
    s.notify("basalt late", "x") catch {};
}

test "空闲时等通知：来了一条就回来，不等后面别的消息" {
    var l = open() ?? return;
    defer l.close();
    var s = open() ?? return;
    defer s.close();
    try l.listen("basalt late");
    var t = try thread.spawn(testing.allocator(), .{}, notify_soon, .{&s});
    var n = try l.wait_notification();
    defer n.deinit(testing.allocator());
    t.join();
    try #expect(n.payload == "x");
}
