# basalt-mysql

MySQL / MariaDB driver for the basalt language: the client/server protocol implemented in basalt (no libmysqlclient), TLS, caching_sha2_password / mysql_native_password, binary prepared statements.

> 设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> basalt-sql-drive 仓库的 `mysql` 包（统一抽象在同仓库的 `sql` 包，见仓库根的 README 和 docs/design.md）。

## 接法

纯 basalt 实现协议，不用 libmysqlclient：握手 v10、认证插件（`caching_sha2_password`、`mysql_native_password`）、握手里 TLS 升级；`COM_QUERY`（文本）和 `COM_STMT_PREPARE / EXECUTE`（二进制，参数带类型和 NULL 位图）；`IN (…)` 按 1、2、4、8… 分档生成语句变体、参数补齐（没有数组参数）；连接池。

参考：`myzql`、`go-sql-driver/mysql`、`mysql_async` / `mysql_common`；MariaDB 的协议文档。MySQL 与 MariaDB 的认证、`RETURNING` 等差异在方言里处理。

## 依赖

std.io.net、std.tls、std.crypto（SHA-1、SHA-256）。同仓库的 `sql` 包（统一契约、参数值、行解码和类型钩子、连接串的公共部分、连接池）。

## 许可证

Apache-2.0（同 basalt）。
