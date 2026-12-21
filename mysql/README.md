# basalt-mysql

MySQL / MariaDB driver for the basalt language: the client/server protocol implemented in basalt (no libmysqlclient), TLS, caching_sha2_password / mysql_native_password, binary prepared statements.

> 状态：骨架（2026-12-20 建仓）。设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> Status: skeleton. [basalt](https://github.com/kenconnet666/basalt) is a self-hosted systems language; this is one of its database drivers (with `basalt-sqlite`, `basalt-postgres`, `basalt-mysql`).

## 接法

纯 basalt 实现协议，不用 libmysqlclient：握手 v10、认证插件（`caching_sha2_password`、`mysql_native_password`）、握手里 TLS 升级；`COM_QUERY`（文本）和 `COM_STMT_PREPARE / EXECUTE`（二进制，参数带类型和 NULL 位图）；`IN (…)` 按 1、2、4、8… 分档生成语句变体、参数补齐（没有数组参数）；连接池。

参考：`myzql`、`go-sql-driver/mysql`、`mysql_async` / `mysql_common`；MariaDB 的协议文档。MySQL 与 MariaDB 的认证、`RETURNING` 等差异在方言里处理。

## 依赖

std.io.net、std.tls、std.crypto（SHA-1、SHA-256）。三个驱动共用的部分（驱动协议、行解码、连接池、URI、错误种类、类型映射的钩子）放在 basalt 的 `std.db`，见 basalt 仓库的 `docs/query.md`。

## 许可证

Apache-2.0（同 basalt）。
