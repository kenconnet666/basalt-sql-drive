# basalt-sqlite 设计

## 1. 接法

直接调 C：官方 amalgamation 的 `sqlite3.c`（放 `vendor/`），用 basalt 的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`SQLITE_CONFIG_MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志。SQLite 的调用是阻塞的，事件版 `Io` 下丢到任务池的阻塞线程上跑。

## 2. 类型映射

basalt 的类型和数据库类型的对应、`NULL` 和 `?T`、日期时间、decimal、uuid、json、数组、枚举，见 basalt 仓库 `docs/query.md` 的“类型映射”一节（总表在 std.db）；这里只写这个数据库特有的差异。
