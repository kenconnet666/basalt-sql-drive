# basalt-postgres

PostgreSQL driver for the basalt language: the v3 wire protocol implemented in basalt (no libpq), TLS, SCRAM-SHA-256, extended query protocol with statement cache and pipelining, binary results.

> 设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> basalt-sql-drive 仓库的 `postgres` 包（统一抽象在同仓库的 `sql` 包，见仓库根的 README 和 docs/design.md）。

## 接法

纯 basalt 实现线协议 v3，不用 libpq：StartupMessage、认证（明文 / md5 / SCRAM-SHA-256）、`SSLRequest` 后用 `std.tls` 升级；扩展查询协议（`Parse` / `Bind` / `Describe` / `Execute` / `Sync`）；预编译语句名由编译期的 SQL 哈希算好；多条语句流水线；二进制结果；`= ANY($1)` 的数组参数；连接池、`CancelRequest`、`COPY`、`LISTEN / NOTIFY`。

参考：`pg.zig`、`rust-postgres`（postgres-protocol）、`pgx`；协议文档 `protocol.sgml`。

## 依赖

std.io.net、std.tls、std.crypto（HMAC、SHA-256、PBKDF2、MD5）。同仓库的 `sql` 包（统一契约、参数值、行解码和类型钩子、连接串的公共部分、连接池）。

## 许可证

Apache-2.0（同 basalt）。
