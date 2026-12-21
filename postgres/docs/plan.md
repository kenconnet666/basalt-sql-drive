# postgres 包的计划（basalt-sql-drive）

| 步 | 内容 | 状态 |
|---|---|---|
| 0 | 线协议编解码（`protocol.bsl`：Writer / Reader / frame / error_field）、SCRAM-SHA-256 客户端（`scram.bsl`，RFC 7677 的例子字节对） | ✅（2026-12-20） |
| 1 | 连接、启动、认证（明文、md5、SCRAM-SHA-256）、TLS（`SSLRequest` + std.tls，系统根证书或自带的 roots）、简单查询（对 WSL 里的 PostgreSQL 19 实测） | ✅ |
| 2 | 查询、按位置解码一行（std.db.decode；类型映射的默认规则见 design.md 第 2 节；用户类型经 DbType / to_db / from_db 钩子） | ✅ |
| 3 | 参数绑定：扩展查询协议一次流水线（参数和结果按文本）；命名的预备语句和缓存（`Options.statement_cache`，默认 64，0 关掉；淘汰、出错的语句顺带 Close） | ✅；二进制格式、数组参数 ⬜ |
| 4 | 事务（`tx.bsl`：`begin(conn, opts)`、隔离级别 / 只读、`savepoint`、`commit` / `rollback`，`defer` 自动回滚） | ✅ |
| 5 | 连接串（`url.bsl`：`postgres://` / `postgresql://`、%XX、`sslmode`、`statement_cache`，不认识的参数报错；`connect_url` 查主机、逐个地址试连） | ✅（2026-12-21） |
| 6 | 真数据库的测试（basalt-query 的 CI 三个容器并行）、和内存查询的差分测试（basalt-query/postgres/diff_test.bsl） | ✅ |
| 7 | 取消（CancelRequest：`cancel_token()` / `CancelToken.cancel`，真库测过）✅；语句超时（Options.statement_timeout_ms，进启动消息、超时报 57014；连接串 statement_timeout、pplication_name）✅；（ping 做了：Conn.ping）、池用 sql.Pool（借出前 ping 空闲久的连接） | ⬜ |
| 8 | 流式读行（`stream_params`，统一契约的游标用它）✅；LISTEN / NOTIFY ✅（等通知的超时要 std 的套接字读超时）；COPY ✅（`copy_in` / `copy_out`）；批量 / 流水线 | 🟡 |
| 9 | 统一契约（sql.Conn：`execute` / `cursor` / `ping`，`returning = true`，影响行数解析命令标签；contract_test.bsl） | ✅（2026-12-21） |
