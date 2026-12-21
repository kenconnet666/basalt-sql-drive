# basalt-postgres

PostgreSQL driver for the basalt language: the v3 wire protocol implemented in basalt (no libpq), TLS, SCRAM-SHA-256, extended query protocol with statement cache and pipelining, binary results.

> 状态：骨架（2026-12-20 建仓）。设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> Status: skeleton. [basalt](https://github.com/kenconnet666/basalt) is a self-hosted systems language; this is one of its database drivers (with `basalt-sqlite`, `basalt-postgres`, `basalt-mysql`).

## 接法

纯 basalt 实现线协议 v3，不用 libpq：StartupMessage、认证（明文 / md5 / SCRAM-SHA-256）、`SSLRequest` 后用 `std.tls` 升级；扩展查询协议（`Parse` / `Bind` / `Describe` / `Execute` / `Sync`）；预编译语句名由编译期的 SQL 哈希算好；多条语句流水线；二进制结果；`= ANY($1)` 的数组参数；连接池、`CancelRequest`、`COPY`、`LISTEN / NOTIFY`。

参考：`pg.zig`、`rust-postgres`（postgres-protocol）、`pgx`；协议文档 `protocol.sgml`。

## 依赖

std.io.net、std.tls、std.crypto（HMAC、SHA-256、PBKDF2、MD5）。三个驱动共用的部分（驱动协议、行解码、连接池、URI、错误种类、类型映射的钩子）放在 basalt 的 `std.db`，见 basalt 仓库的 `docs/query.md`。

## 许可证

Apache-2.0（同 basalt）。
