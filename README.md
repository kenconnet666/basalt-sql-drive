# basalt-sqlite

SQLite driver for the basalt language: the official C library called through its hooks (our allocator, locks, logging), typed rows, :memory: databases.

> 状态：骨架（2026-12-20 建仓）。设计见 [docs/design.md](docs/design.md)，进度见 [docs/plan.md](docs/plan.md)。
> Status: skeleton. [basalt](https://github.com/kenconnet666/basalt) is a self-hosted systems language; this is one of its database drivers (with `basalt-sqlite`, `basalt-postgres`, `basalt-mysql`).

## 接法

直接调 C：官方 amalgamation 的 `sqlite3.c`（放 `vendor/`），用 basalt 的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`SQLITE_CONFIG_MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志。SQLite 的调用是阻塞的，事件版 `Io` 下丢到任务池的阻塞线程上跑。

`:memory:` 数据库让整条查询流水线的测试不需要任何外部服务。

## 依赖

无（只依赖 basalt 的 std）。三个驱动共用的部分（驱动协议、行解码、连接池、URI、错误种类、类型映射的钩子）放在 basalt 的 `std.db`，见 basalt 仓库的 `docs/query.md`。

## 许可证

Apache-2.0（同 basalt）。
