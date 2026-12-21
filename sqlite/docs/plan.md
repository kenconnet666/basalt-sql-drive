# basalt-sqlite 计划

| 步 | 内容 | 状态 |
|---|---|---|
| 0 | amalgamation 放进 `vendor/`、`package.jsonc` 登记 C 源和 `c` 模块、直接调 C 的冒烟测试（`tests/smoke.bsl`：`:memory:` 建表、插入、查询、`NULL`） | ✅（2026-12-20） |
| 1 | 连接、执行一条没有结果的语句（`exec`），封装成 `Db` | ✅（2026-12-20） |
| 2 | 查询、按位置解码一行（类型映射的默认规则，design.md 第 2 节） | ✅（2026-12-20） |
| 3 | 预编译语句和缓存、参数绑定 | ✅（2026-12-20） |
| 4 | 事务（`begin` / `commit` / `rollback`，`defer` / `errdefer` 的写法） | ✅（2026-12-20） |
| 5 | 连接池、超时、取消 | ⬜ |
| 6 | 真数据库的测试（CI 的 services），和内存查询的差分测试 | ⬜ |
| 9 | 统一契约（sql.Conn：`execute` / `cursor` / `ping`，游标在语句缓存借出的语句上走；contract_test.bsl） | ✅（2026-12-21） |
