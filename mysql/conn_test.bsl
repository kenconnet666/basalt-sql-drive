// 连真的 MySQL（WSL 里的容器 mysql:lts，127.0.0.1:53306，用户 / 密码 / 库都是 basalt；没有就跳过）。
// caching_sha2_password 要先在服务器缓存里：用 mysql 客户端以这个用户登录一次。
import std.core.testing;
import std.io;
import std.tls;
import sql as db;
import std.core.time;
import std.thread;
import std.core.mem;

fn open() ?Conn {
    return Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt"
    }) catch null;
}

test "简单查询" {
    var c = open() ?? {
        io.println("skip: no MySQL on 127.0.0.1:53306");
        return;
    };
    defer c.close();
    var r = try c.query("select 1 as one, 'x' as s, null as n");
    defer r.deinit();
    try #expect(r.ncols == 3 and r.rows() == 1);
    try #expect(r.get(0, 0).! == "1");
    try #expect(r.get(0, 1).! == "x");
    try #expect(r.get(0, 2) == null);
    try #expect(r.names.items[1] == "s");
}

test "ping 和连接串：COM_PING 回 OK，connect_url 查 localhost 连上" {
    var c = open() ?? return;
    defer c.close();
    try c.ping();
    try c.ping(); // 连着发两次：OK 包读干净了，序号从 0 重来
    var u = mysql_url("mysql://basalt:basalt@localhost:53306/basalt?statement_cache=4") ?? return;
    defer u.close();
    try u.ping();
    var r = try u.query("select database()");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "basalt");
}

fn mysql_url(text: []const u8) ?Conn {
    return connect_url(testing.allocator(), io.blocking(), text) catch null;
}

test "DDL 和多行" {
    var c = open() ?? return;
    defer c.close();
    var d = try c.query("drop table if exists t_basalt");
    d.deinit();
    var e = try c.query("create table t_basalt(id int primary key auto_increment, name varchar(20))");
    e.deinit();
    var i = try c.query("insert into t_basalt(name) values ('ada'), (null)");
    defer i.deinit();
    try #expect(i.affected_rows == 2);
    var q = try c.query("select id, name from t_basalt order by id");
    defer q.deinit();
    try #expect(q.rows() == 2);
    try #expect(q.get(0, 1).! == "ada" and q.get(1, 1) == null);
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
        try #expect(c.last_code == 1146);
        return;
    };
    bad.deinit();
    try #expect(false);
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

test "带参数的查询（二进制协议）" {
    var c = open() ?? return;
    defer c.close();
    const none: ?i32 = null;
    var r = try c.query_args(
        "select cast(? as signed) + cast(? as signed) as sum, cast(? as char) as s, ? as n, cast(? as signed) as b, 1.5e0 as f, date('2026-12-20') as d",
        .{ 40 as i64, 2 as i64, "it's", none, true }
    );
    defer r.deinit();
    const Row = struct { sum: i64, s: []const u8, n: ?i32, b: bool, f: f64, d: []const u8 };
    const row = try r.decode(Row, 0);
    try #expect(row.sum == 42
        and row.s == "it's"
        and row.n == null
        and row.b
        and row.f == 1.5
        and row.d == "2026-12-20");
}

test "二进制协议里负的有符号整数（tiny / short / long / longlong）读对，不停下" {
    var c = open() ?? return;
    defer c.close();
    var r = try c.query_args("select cast(? as signed) as a, cast(-7 as signed) as b", .{-9000000000 as i64});
    defer r.deinit();
    try #expect(r.get(0, 0).! == "-9000000000" and r.get(0, 1).! == "-7");
    var d = try c.query("drop table if exists t_neg");
    d.deinit();
    var e = try c.query("create table t_neg(a tinyint, b smallint, c int, d bigint)");
    e.deinit();
    var i = try c.query("insert into t_neg values (-1, -300, -70000, -9000000000)");
    i.deinit();
    var q = try c.query_args("select a, b, c, d from t_neg where a < ?", .{0 as i64});
    defer q.deinit();
    try #expect(q.get(0, 0).! == "-1"
        and q.get(0, 1).! == "-300"
        and q.get(0, 2).! == "-70000"
        and q.get(0, 3).! == "-9000000000");
}

test "二进制的写入和读出" {
    var c = open() ?? return;
    defer c.close();
    var d = try c.query("drop table if exists t_bin");
    d.deinit();
    var e = try c.query("create table t_bin(id bigint unsigned primary key, name varchar(20), at datetime(3), score double)");
    e.deinit();
    var i = try c.query_args("insert into t_bin values (?, ?, ?, ?)", .{
        18446744073709551615 as u64, "ada", "2026-12-20 07:30:01.250", 2.5 as f64
    });
    defer i.deinit();
    try #expect(i.affected_rows == 1);
    var q = try c.query_args("select id, name, at, score from t_bin where id = ?", .{18446744073709551615 as u64});
    defer q.deinit();
    try #expect(q.get(0, 0).! == "18446744073709551615");
    try #expect(q.get(0, 1).! == "ada");
    try #expect(q.get(0, 2).! == "2026-12-20 07:30:01.250000");
    try #expect(q.get(0, 3).! == "2.5");
}

// TLS：服务器是 WSL 里用同一份自签证书起的 MySQL 容器（127.0.0.1:53307，证书 tests/server.crt；没有就跳过）。
// 这个用户没登录过，caching_sha2 的缓存是空的：第一次登录走的就是完整认证（在 TLS 上直接发密码）
test "TLS：SSLRequest 升级、自签证书当根、完整认证、查询" {
    const crt = #embed_file("tests/server.crt");
    var store = tls.RootStore.init(testing.allocator());
    defer store.deinit();
    _ = store.add_pem(crt);
    const roots = store.roots();
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53307), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .tls = .{ .host = "localhost", .roots = &roots }
    }) catch |e| {
        io.println($"skip: TLS server on 127.0.0.1:53307 not usable ({#error_name(e)})");
        return;
    };
    defer c.close();
    io.println("TLS connected");
    var r = try c.query("show session status like 'Ssl_cipher'");
    defer r.deinit();
    try #expect(r.get(0, 1).!.len > 0);
}

test "TLS：证书不认识时握手失败，不是悄悄降级" {
    var store = tls.RootStore.init(testing.allocator());
    defer store.deinit();
    const roots = store.roots();
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53307), .{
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

// 没有 TLS 的完整认证：用户刚建、不在服务器的 caching_sha2 缓存里，第一次登录要走 RSA 公钥加密密码
// （测试容器：127.0.0.1:53306，root 密码 basalt；每次先重建用户，保证缓存是空的；没有容器就跳过）
test "没有 TLS 的完整认证：向服务器要 RSA 公钥、OAEP 加密密码" {
    var root = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "root",
        .password = "basalt",
        .database = "basalt"
    }) catch |e| {
        io.println($"skip: MySQL root login failed ({#error_name(e)})");
        return;
    };
    const setup = [_][]const u8{
        "drop user if exists 'rsa_user'@'%'",
        "create user 'rsa_user'@'%' identified with caching_sha2_password by 's3cret-Pa55'",
        "grant select on basalt.* to 'rsa_user'@'%'", "flush privileges"
    };
    for sql in setup {
        var r = try root.query(sql);
        r.deinit();
    }
    root.close();
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "rsa_user",
        .password = "s3cret-Pa55",
        .database = "basalt"
    }) catch |e| {
        io.println($"full auth failed: {#error_name(e)}");
        try #expect(false);
        return;
    };
    defer c.close();
    io.println("RSA full auth ok");
    var r = try c.query("select current_user()");
    defer r.deinit();
    try #expect(r.get(0, 0).!.len > 0);
    // 错的密码要被拒（不是卡住、也不是悄悄过）
    var bad = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "rsa_user",
        .password = "wrong",
        .database = "basalt"
    }) catch return;
    bad.close();
    try #expect(false);
}

fn open_with(opts_cache: u32) ?Conn {
    return Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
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
        try #expect((try one(&c, "select ? + 1", i)) == i + 1);
    }
    try #expect(c.cache.items.len == 1);
    try #expect((try one(&c, "select ? * 2", 5)) == 10);
    try #expect((try one(&c, "select ? * 3", 5)) == 15);
    try #expect(c.cache.items.len == 2); // 容量 2：第三条把最久没用的（+ 1）淘汰了
    try #expect((try one(&c, "select ? + 1", 41)) == 42); // 被淘汰过的再来：重新 PREPARE
    try #expect(fails(&c, "select * from no_such_table_xyz where id = ?", 1)); // PREPARE 就失败：不进缓存
    try #expect(c.cache.items.len == 2);
    try #expect((try one(&c, "select ? * 3", 6)) == 18);
}

test "语句缓存：statement_cache = 0 不缓存" {
    var c = open_with(0) ?? return;
    defer c.close();
    for k in [0..3) {
        const i = k as i64;
        try #expect((try one(&c, "select ? + 1", i)) == i + 1);
    }
    try #expect(c.cache.items.len == 0);
}

const Sleeper = struct {
    conn: *Conn,
    value: []const u8 = "",
    finished: bool = false,
};

fn run_sleep(s: *Sleeper) void {
    var r = s.conn.query("select sleep(10)") catch {
        s.finished = true;
        return;
    };
    defer r.deinit();
    s.value = if (r.get(0, 0)) |v| (if (v.len > 0 and v[0] == '1') "1" else "0") else "";
    s.finished = true;
}

test "取消：别的线程拿 cancel_token 发 KILL QUERY，SLEEP 提前返回 1" {
    var c = open() ?? return;
    defer c.close();
    var s = Sleeper{ .conn = &c };
    const started = time.Instant.now();
    var t = try thread.spawn(testing.allocator(), .{}, run_sleep, .{&s});
    thread.sleep(time.Duration.from_ms(300));
    try c.cancel_token().cancel(testing.allocator(), io.blocking());
    t.join();
    try #expect(s.finished and s.value == "1"); // SLEEP 被打断时返回 1
    try #expect(started.elapsed().ms() < 5000);
    var r = try c.query("select 1"); // 连接还能用
    r.deinit();
}

test "语句超时：statement_timeout_ms 设会话的 max_execution_time，超时的 SELECT 报 3024" {
    var c = Conn.connect(testing.allocator(), io.blocking(), io.Address.localhost(53306), .{
        .user = "basalt",
        .password = "basalt",
        .database = "basalt",
        .statement_timeout_ms = 200
    }) catch return;
    defer c.close();
    var s = try c.query("select @@session.max_execution_time");
    defer s.deinit();
    try #expect(s.get(0, 0).! == "200");
    const started = time.Instant.now();
    var r = c.query("select sleep(5) from dual where 1 = 1") catch {
        try #expect(c.last_code == 3024);
        try #expect(started.elapsed().ms() < 3000);
        return;
    };
    defer r.deinit();
    // 有的版本里被打断的 SLEEP 不报错、返回 1：也算提前结束
    try #expect(started.elapsed().ms() < 3000 and r.get(0, 0).![0] == '1');
}

test "流式读行：一行一行从连接上读；没读完就 deinit 也能接着发下一条" {
    var c = open() ?? return;
    defer c.close();
    try stream_all(&c);
    try stream_partly(&c);
    var r = try c.query("select 42");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "42");
}

fn stream_all(c: *Conn) !void {
    var s = try c.stream_params(
        "with recursive g(n) as (select 1 union all select n + 1 from g where n < ?) select n, concat('r', n) from g",
        &.{"1000"}
    );
    defer s.deinit();
    var n: i64 = 0;
    var sum: i64 = 0;
    while (try s.next()) {
        n += 1;
        sum += try s.column(i64, 0);
        if (n == 1000) try #expect((try s.column([]const u8, 1)) == "r1000");
    }
    try #expect(n == 1000 and sum == 500500);
}

// 只读三行就不要了：deinit 把剩下的读掉
fn stream_partly(c: *Conn) !void {
    var s = try c.stream_params(
        "with recursive g(n) as (select 1 union all select n + 1 from g where n < 500) select n from g",
        &.{}
    );
    defer s.deinit();
    for _ in [0..3) { _ = try s.next(); }
}

test "多结果集：CALL 回两个结果集加一个 OK；query / query_params 给第一个、后面的读掉，连接接着能用；query_all 全给" {
    var c = open() ?? return;
    defer c.close();
    try run(&c, "drop procedure if exists basalt_two");
    try run(&c, "create procedure basalt_two() begin select 1 as a; select 'x' as b, 2 as c; end");
    defer run(&c, "drop procedure basalt_two") catch {};
    try first_only(&c, false);
    try first_only(&c, true);
    try all_results(&c);
    var after = try c.query("select 42");
    defer after.deinit();
    try #expect(after.get(0, 0).! == "42");
}

fn run(c: *Conn, sql: []const u8) !void {
    var r = try c.query(sql);
    r.deinit();
}

fn first_only(c: *Conn, params: bool) !void {
    var r = if (params) try c.query_params("call basalt_two()", &.{}) else try c.query("call basalt_two()");
    defer r.deinit();
    try #expect(r.get(0, 0).! == "1");
}

fn all_results(c: *Conn) !void {
    var all = try c.query_all("call basalt_two()");
    defer {
        for *x in all.items { x.deinit(); }
        all.deinit();
    }
    try #expect(all.items.len == 3);
    try #expect(all.items[0].get(0, 0).! == "1"
        and all.items[1].get(0, 0).! == "x"
        and all.items[1].ncols == 2
        and all.items[2].ncols == 0);
}

test "大参数：超过 1 MiB 的走 COM_STMT_SEND_LONG_DATA 分块送，读回来一样" {
    var c = open() ?? return;
    defer c.close();
    try run(&c, "drop table if exists long_t");
    try run(&c, "create table long_t (id int, body longtext)");
    defer run(&c, "drop table long_t") catch {};
    const big = mem.alloc(c.a, u8, 3 * 1024 * 1024 + 17);
    defer mem.free(c.a, big);
    for *b, i in big, [0..) { b.* = "abcdefghij"[i % 10]; }
    var w = try c.query_params("insert into long_t values (?, ?)", &.{ "1", big });
    w.deinit();
    try check_long(&c, big);
}

fn check_long(c: *Conn, big: []const u8) !void {
    var r = try c.query_params("select length(body), body from long_t where id = ?", &.{"1"});
    defer r.deinit();
    try #expect(r.get(0, 0).! == "3145745" and r.get(0, 1).! == big);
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
    if (r) |_| try #expect(true) else |e| try #expect(e == error.canceled);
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
    try check_limits(&c, "select sleep(10)");
}
