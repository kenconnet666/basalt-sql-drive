# basalt-postgres 设计

## 1. 接法

纯 basalt 实现线协议 v3，不用 libpq：StartupMessage、认证（明文 / md5 / SCRAM-SHA-256）、`SSLRequest` 后用 `std.tls` 升级；扩展查询协议（`Parse` / `Bind` / `Describe` / `Execute` / `Sync`）；预编译语句名由编译期的 SQL 哈希算好；多条语句流水线；二进制结果；`= ANY($1)` 的数组参数；连接池、`CancelRequest`、`COPY`、`LISTEN / NOTIFY`。

## 2. 类型映射

basalt 的类型和数据库类型的对应、`NULL` 和 `?T`、日期时间、decimal、uuid、json、数组、枚举，见 basalt 仓库 `docs/query.md` 的“类型映射”一节（总表在 std.db）；这里只写这个数据库特有的差异。
