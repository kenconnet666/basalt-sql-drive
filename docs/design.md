# basalt-sql-drive 的设计

用户 2026-12-20 定三个驱动（SQLite、PostgreSQL、MySQL）做成公开仓库；2026-12-21 定把三个仓库和 `std.db` 并成这一个仓库：一个工作区、分好包，
统一抽象和具体的驱动分开，配合 basalt-query 的 LINQ 查询。查询（LINQ）和 SQL 翻译在 [basalt-query](https://github.com/kenconnet666/basalt-query)。
参考仓库在 `C:\code\refs`：`pgx`、`rust-postgres`、`pg.zig`、`go-sql-driver-mysql`、`mysql_async`、`mysql_common`、`myzql`、`rusqlite`、`zig-sqlite`、`sqlx`、
`efcore`、`linq2db`、`npgsql`，`db-docs/` 里有 PG 的协议文档和 SQLite 的 amalgamation。

## 1. 接法

| | 接法 | 理由 |
|---|---|---|
| SQLite | 直接调 C：官方 amalgamation 的 `sqlite3.c`（放驱动仓库的 `vendor/`），我们的 clang 编、按内容缓存；经 `sqlite3_config` 的钩子（`MALLOC` / `MUTEX` / `LOG`）接上 basalt 的分配器、锁、日志；调用是阻塞的，事件版 `Io` 下放到任务池的阻塞线程 | 用户 2026-12-10 定（build.md 5.1）：几十万行、安全相关 |
| PostgreSQL | 纯 basalt 的线协议 v3，不用 libpq：认证（明文 / md5 / SCRAM-SHA-256）、`SSLRequest` 后 `std.tls`；扩展查询协议、预编译语句名由编译期的 SQL 哈希算好、流水线、二进制结果、`= ANY($1)` 数组参数、连接池、`CancelRequest`、`COPY`、`LISTEN / NOTIFY` | libpq 要拖 OpenSSL / GSS，自带阻塞 IO 和线程，接不进事件版 `Io` 和结构化取消；协议公开稳定 |
| MySQL / MariaDB | 纯 basalt 的协议，不用 libmysqlclient：握手 v10、`caching_sha2_password` / `mysql_native_password`、握手里 TLS 升级；`COM_QUERY` 和 `COM_STMT_PREPARE / EXECUTE`（二进制）；`IN (…)` 按 1、2、4、8… 分档生成语句变体、参数补齐（没有数组参数） | 同上；libmysqlclient 是 GPL、Connector/C 是 LGPL |

有的零件：`std.io.net` 的 `TcpStream`（阻塞和事件两种 `Io`）、`std.tls.Conn.connect`（HTTP 客户端在用）、`std.crypto`（SHA-1 / SHA-2 / HMAC / HKDF、RSA、`kdf`）。
先做 SQLite（整条流水线端到端、测试用 `:memory:` 零依赖），再 PostgreSQL，再 MySQL。

## 2. 包和分层

```
basalt-sql-drive/
  sql/        包 sql        统一抽象：驱动的契约（Conn、Rows、Exec）和照契约写的通用用法（all / one / exec）、参数值（Value、value_of、texts、own）、
                            行解码（decode / decode_keyed / read_column / parse_text 和类型钩子）、连接串的公共部分（parse_count、dial）、连接池（Pool）
  sqlite/     包 sqlite     SQLite：直接调 C（vendor/ 里的 amalgamation），Db / Stmt / 语句缓存 / 事务 / 打开选项
  postgres/   包 postgres   PostgreSQL：纯 basalt 的线协议 v3，认证、TLS、扩展查询、语句缓存、事务、连接串
  mysql/      包 mysql      MySQL：纯 basalt 的协议，认证（含 RSA）、TLS、预备语句、语句缓存、事务、连接串
```

只往下依赖：`sql` 不依赖任何数据库；三个驱动依赖 `sql`；basalt-query 的 `query` 依赖 `sql`（照契约写泛型执行 `query.Adapter`），它的适配包再依赖具体的驱动。

**统一抽象和具体使用的分别**（自己定的，照 Go 的 `database/sql/driver` 和 sqlx 的分层）：
- **契约**是 `sql.Conn` 接口（按结构满足，不写 impl）：`execute(text, args) !Exec`、`cursor(text, args) !Rows`、`command(text)`（BEGIN、SAVEPOINT 这类控制语句走文本协议：MySQL 的预处理协议不认它们；basalt-query 的事务经它发）、`ping()`、`close()`，关联常量 `Rows`（游标类型）和 `returning`
  （插入后拿主键写不写 `RETURNING`）；游标要 `next()`、`deinit()` 和 `column(T, i)`（泛型方法写不进接口，`decode` 按名字找）。参数是 `sql.Value`，SQL 的占位符照各家写法；
- **跟数据库无关的代码**（basalt-query 的 ORM、迁移、连接池、应用里的通用代码）照契约写泛型（`where C: sql.Conn`），编译期按具体的驱动展开、没有间接调用；
- **只用一个数据库时**直接用驱动自己完整的 API（预备语句、事务的选项、TLS、文本结果、SQLite 的打开选项……），契约只是它们上面很薄的一层；
- 数据库之间的差别都留在驱动里：参数怎么绑（SQLite 按类型；PG / MySQL 文本协议、布尔写 `t` / `1`）、影响的行数从哪来（PG 解析命令标签）、新行的 id 从哪来。

原来的 `std.db`（行解码、文本值解析、类型钩子）并进 `sql` 包，`std` 里不再有数据库的东西（用户 2026-12-21 定）。

## 3. 类型映射

机制：每个驱动声明一张“能直接支持的类型表”；用户类型走钩子；编译期按 `Row` 字段类型选编码和解码；**不支持的类型在查询处就是编译错误**，不留到运行时。

| basalt | PostgreSQL（二进制） | MySQL（二进制协议） | SQLite |
|---|---|---|---|
| `bool` | `bool` | `TINYINT(1)` | INTEGER 0/1 |
| `i8` / `i16` / `i32` / `i64` | `int2` / `int2` / `int4` / `int8` | `TINYINT` / `SMALLINT` / `INT` / `BIGINT` | INTEGER |
| `u8` / `u16` / `u32` | `int2` / `int4` / `int8`（PG 无无符号，放大一级） | 对应的 `UNSIGNED` | INTEGER |
| `u64` | `numeric` | `BIGINT UNSIGNED` | INTEGER，超过 `i64` 最大值运行时报错 |
| `f32` / `f64` | `float4` / `float8` | `FLOAT` / `DOUBLE` | REAL |
| `d64`…`d512`（decimal） | `numeric` | `DECIMAL`（文本） | 文本（默认，避免精度丢失） |
| `[]const u8`（文本） | `text` / `varchar` | `VARCHAR` / `TEXT`（`utf8mb4`） | TEXT |
| `Bytes`（字节，与文本区分） | `bytea` | `BLOB` | BLOB |
| `Date` / `Time` / `DateTime`（无时区） | `date` / `time` / `timestamp` | `DATE` / `TIME` / `DATETIME(6)` | 文本 ISO 8601 |
| `Instant`（UTC 时间点） | `timestamptz` | `TIMESTAMP`（连接时区设成 UTC） | ISO 文本（列属性可选整数毫秒） |
| `Uuid` | `uuid` | `BINARY(16)` | BLOB（列属性可选文本） |
| `json.Value` / 可 `json_parse` 的类型 | `jsonb` | `JSON` | TEXT |
| `[]T`（数组） | 原生数组 | 编译错误（或 JSON） | 编译错误（或 JSON） |
| 枚举 | 文本名（或 PG 的 `ENUM`）；`@column(.as = .int)` 存整数 | `ENUM` 或整数 | 文本名或整数 |
| `?T` | `NULL` | `NULL`（二进制协议是 NULL 位图） | `NULL` |
| 值对象（嵌套结构体） | 展开成多列，列名带前缀 | 同 | 同 |

解码规则：
1. **按位置解码**：`Plan(Row)` 的 SQL 里列的顺序就是 `Row` 字段展开后的顺序，不按列名查；
2. **首次执行校验一次**：预编译语句第一次执行时核对服务器返回的列类型和 `Row` 字段（“第 3 列是 text，期望 i64”），以后不再查；
3. 文本和字节的切片只在下一次 `next()` 之前有效，`collect` 时拷进分配器（同 SQLite 的 `sqlite3_column_text`）；
4. 默认规则用列属性覆盖：`@column(.type = .text)`、`@column(.name = "user_name")`、`@column(.time = .unix_ms)`。

用户自己的类型（用户 2026-12-20 定的约定）：写 `pub const DbType = i64;`（库里存什么，标量类型）、`pub fn to_db(self) DbType`（写：`sql.value_of` 认）、
`pub fn from_db(x: DbType) Self` 或 `!Self`（读：`sql.read_column` 认；没有失败路径的不用写 `!`）；可选的 `?Self` 的 NULL 是 null、不进钩子，单列的结果也走钩子。

```zig
pub const Money = struct {
    cents: i64,
    pub const DbType = i64;
    pub fn to_db(self: Money) i64 { return self.cents; }
    pub fn from_db(x: i64) !Money { if (x < 0) return error.bad_value; return .{ .cents = x }; }
};
```

## 4. 已定

1. SQLite 的时间默认存 ISO 8601 文本（可读、好调试，和 PG / MySQL 的行为一致），列属性可以改成整数毫秒；
2. `Date` / `DateTime` / `Instant` 在 `std.core.time`，`Uuid` 和字节序读写在 `std.core.bytes`，URL 解析在 `std.core.text.url`（这些是通用的，留在 std）；
3. 语句缓存三个库都做（用户 2026-12-21 定）；各驱动做到哪了在它们自己的 `docs/plan.md`。
