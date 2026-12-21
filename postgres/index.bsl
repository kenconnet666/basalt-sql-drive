//*
basalt-postgres：纯 basalt 实现的 PostgreSQL 线协议 v3，不用 libpq。
已做：StartupMessage、认证（明文、SCRAM-SHA-256）、简单查询、扩展查询协议的带参数查询（文本参数）、结果按位置解码成结构体（sql.decode）。
md5 认证做了（PostgreSQL 18 起已弃用，但老库和托管库还在用；std.crypto 里的 Md5 只给它用）。
TLS：`Options.tls = .{ .host = …, .roots = … }`（SSLRequest 后用 std.tls 握手；不给 roots 用系统根证书，自签的服务器装进 RootStore 传 roots）。
语句缓存做了（命名的预备语句，`Options.statement_cache` 默认 64 条，0 是关掉）。连接串：`connect_url(a, io, "postgres://u:p@host/db?sslmode=require")`（url.bsl）。取消：`conn.cancel_token()` 交给别的线程，`token.cancel(a, io)` 另开连接发 CancelRequest。流式读行：`conn.stream_params(sql, params)` 一行一行从连接上读（统一契约的 cursor 也用它）。LISTEN / NOTIFY：`listen`、`unlisten`、`notify`，收到的通知 `take_notification()` 取、`wait_notification()` 等（查询中途到的先收着）。COPY：`copy_in(sql)` 给写入器（`write` / `finish` 给行数 / `abort`），`copy_out(sql)` 一段一段读；`query` 里写了 COPY FROM STDIN 不会卡住（发 CopyFail）。数组参数：`array_text(a, 切片)` 写成数组字面量当文本参数传，SQL 里 `any($1::int8[])`。还没做：二进制结果、等通知的超时。

    var conn = try postgres.Conn.connect(a, io.blocking(), io.Address.localhost(5432), .{ .user = "u", .password = "p", .database = "d" });
    var r = try conn.query_args("select name from users where id = $1", .{id});
    const row = try r.decode(Row, 0);
*//

pub import .conn.{Conn, Options, TlsOptions, Result};
pub import .tx.{Tx, Isolation};
pub import .tx.begin;
pub import .url.{Target};
pub import .url.parse as parse_url;
pub import .url.connect_url;
pub import .protocol.{array_text};
