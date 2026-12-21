# mysql 包的计划（basalt-sql-drive）

| 步 | 内容 | 状态 |
|---|---|---|
| 0 | 协议编解码（`protocol.bsl`：包、lenenc、握手 v10、OK / ERR、native / caching_sha2 的加密，和 Python hashlib 对过） | ✅（2026-12-20） |
| 1 | 连接、握手、认证（native、caching_sha2 的快速认证和完整认证：TLS 里直接送，没有 TLS 时向服务器要 RSA 公钥做 OAEP）、TLS（SSLRequest + std.tls）、文本查询（对 WSL 里的 MySQL 9.7 实测） | ✅ |
| 2 | 查询、按位置解码一行（std.db.decode；类型映射的默认规则见 design.md 第 2 节；用户类型经 DbType / to_db / from_db 钩子） | ✅ |
| 3 | 参数绑定：COM_STMT_PREPARE / EXECUTE / CLOSE 二进制协议（参数按文本送，结果的二进制值转成文本）；语句缓存（`Options.statement_cache`，默认 64，0 关掉） | ✅；参数按类型编码、COM_STMT_SEND_LONG_DATA ⬜ |
| 4 | 事务（`tx.bsl`：`begin(conn, opts)`、隔离级别 / 只读、`savepoint`、`commit` / `rollback`，`defer` 自动回滚） | ✅ |
| 5 | 连接串（`url.bsl`：`mysql://`、%XX、`ssl-mode`、`statement_cache`，不认识的参数报错；`connect_url` 查主机、逐个地址试连） | ✅（2026-12-21） |
| 6 | 真数据库的测试（basalt-query 的 CI 三个容器并行）、和内存查询的差分测试（basalt-query/mysql/diff_test.bsl） | ✅ |
| 7 | 取消（KILL QUERY：`cancel_token()` / `CancelToken.cancel`，另开连接登录发，真库测过）✅；语句超时（Options.statement_timeout_ms，会话的 max_execution_time、只管 SELECT、超时报 3024；连接串 statement_timeout）✅；（ping 做了：Conn.ping）、池用 sql.Pool（借出前 ping 空闲久的连接） | ⬜ |
| 8 | 流式读行（`stream_params`，统一契约的游标用它）✅；多结果集（`query_all`；别的读法给第一个、后面的读掉）✅ | ✅ |
| 9 | 统一契约（sql.Conn：`execute` / `cursor` / `ping`，新行 id 是 LAST_INSERT_ID；contract_test.bsl） | ✅（2026-12-21） |
