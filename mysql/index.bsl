//*
basalt-mysql：纯 basalt 实现的 MySQL 协议，不用 libmysqlclient。
已做：握手 v10、认证插件（caching_sha2_password 的快速认证、mysql_native_password）、文本查询、带参数的二进制预编译语句、结果按位置解码成结构体（sql.decode）。
TLS：`Options.tls = .{ .host = …, .roots = … }`（握手里先发 SSLRequest 再用 std.tls 握手；不给 roots 用系统根证书）；走 TLS 时 caching_sha2_password 的完整认证也做了。
没有 TLS 时 caching_sha2 的完整认证也做了（向服务器要 RSA 公钥，密码和 nonce 异或后 OAEP 加密）。
语句缓存做了（预备语句 id，`Options.statement_cache` 默认 64 条，0 是关掉）。连接串：`connect_url(a, io, "mysql://u:p@host/db?ssl-mode=required")`（url.bsl）。取消：`conn.cancel_token()` 交给别的线程，`token.cancel(a, io)` 另开连接发 KILL QUERY。流式读行：`conn.stream_params(sql, params)` 一行一行从连接上读（统一契约的 cursor 也用它）。多结果集（CALL 存储过程）：`query` / `query_params` 给第一个、后面的读掉，`query_all` 全给。大参数（1 MiB 以上）先用 COM_STMT_SEND_LONG_DATA 分块送（一个包有 16 MiB 的上限）。

    var conn = try mysql.Conn.connect(a, io.blocking(), io.Address.localhost(3306), .{ .user = "u", .password = "p", .database = "d" });
    var r = try conn.query_args("select name from users where id = ?", .{id});
    const row = try r.decode(Row, 0);
*//

pub import .conn.{Conn, Options, TlsOptions, Result};
pub import .tx.{Tx, Isolation};
pub import .tx.begin;
pub import .url.{Target};
pub import .url.parse as parse_url;
pub import .url.connect_url;
