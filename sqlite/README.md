# basalt-sqlite

SQLite driver for the basalt language: the official C library called through its hooks (our allocator, locks, logging), typed rows, :memory: databases.

> 设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> basalt-sql-drive 仓库的 `sqlite` 包（统一抽象在同仓库的 `sql` 包，见仓库根的 README 和 docs/design.md）。

## 接法

直接调 C：官方 amalgamation 的 `sqlite3.c`（放 `vendor/`），用 basalt 的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`SQLITE_CONFIG_MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志。SQLite 的调用是阻塞的，事件版 `Io` 下丢到任务池的阻塞线程上跑。

`:memory:` 数据库让整条查询流水线的测试不需要任何外部服务。

## 依赖

无（只依赖 basalt 的 std）。同仓库的 `sql` 包（统一契约、参数值、行解码和类型钩子、连接串的公共部分、连接池）。

## 许可证

Apache-2.0（同 basalt）。
