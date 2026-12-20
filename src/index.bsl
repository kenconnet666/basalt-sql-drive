//*
basalt-sqlite：直接调 C：官方 amalgamation 的 `sqlite3.c`（放 `vendor/`），用 basalt 的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`SQLITE_CONFIG_MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志。SQLite 的调用是阻塞的，事件版 `Io` 下丢到任务池的阻塞线程上跑。

骨架：接口和实现按 docs/plan.md 的顺序做。
*//
