# basalt-mysql 设计

## 1. 接法

纯 basalt 实现协议，不用 libmysqlclient：握手 v10、认证插件（`caching_sha2_password`、`mysql_native_password`）、握手里 TLS 升级；`COM_QUERY`（文本）和 `COM_STMT_PREPARE / EXECUTE`（二进制，参数带类型和 NULL 位图）；`IN (…)` 按 1、2、4、8… 分档生成语句变体、参数补齐（没有数组参数）；连接池。

## 2. 类型映射

basalt 的类型和数据库类型的对应、`NULL` 和 `?T`、日期时间、decimal、uuid、json、数组、枚举，见 basalt 仓库 `docs/query.md` 的“类型映射”一节（总表在 std.db）；这里只写这个数据库特有的差异。
