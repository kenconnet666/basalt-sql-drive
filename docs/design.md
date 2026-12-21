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

机制：参数是 `sql.Value`（`value_of(v)` 按 basalt 的类型编译期选种类），驱动按自己的协议送（SQLite 按类型绑；PostgreSQL 的扩展查询、MySQL 的预备语句
都按文本送：`sql.texts`）；读按 `Row` 字段的类型编译期选解法（`read_column` / `parse_text`）。用户类型走钩子；**不支持的类型在用到的地方就是编译错误**。
建表的类型名由 ORM（basalt-query 的 `ddl.bsl` 和各方言的 `type_name`）给，下表的列类型就是它建的。整数、浮点一直支持到语言的上限能放进库里的地方（2026-12-21）。

| basalt | `Value` | PostgreSQL | MySQL | SQLite |
|---|---|---|---|---|
| `bool` | `boolean` | `BOOLEAN` | `BOOLEAN` | INTEGER 0/1 |
| `i8` … `i32`、`u8` … `u16` | `int` | `INTEGER` | `INT` | INTEGER |
| `i64`、`u32`、33 … 63 位 | `int` | `BIGINT` | `BIGINT` | INTEGER |
| `u64` | 值放得进 `i64` 是 `int`、放不进是 `big` | `NUMERIC(20, 0)` | `BIGINT UNSIGNED` | 不写类型：小的存整数、大的存补零到 78 位的文本（文本次序就是数的次序） |
| `i128` / `u128`（65 … 128 位） | 同上 | `NUMERIC(39, 0)` | `DECIMAL(39, 0)` | 同上 |
| 129 … 256 位的 `iN` / `uN` | 同上 | `NUMERIC(78, 0)` | `DECIMAL(65, 0)`（超过 10^65 的值库里报错） | 同上 |
| 更宽的整数 | 编译错误（`value_of` / 建表），用 `DbType` 钩子 | | | |
| `f16` / `bf16` / `f32` / `f64` | `float`（都是 f64 的子集，精确） | `DOUBLE PRECISION` | `DOUBLE` | REAL |
| `f80` / `f128` | `wide_float`（内联的 f128；最短的十进制） | `NUMERIC`（精确，比大小对） | `VARCHAR(64)`（文本） | 不写类型，存文本 |
| `d64` … `d512`（十进制） | `dec` | `NUMERIC` | `DECIMAL(38, 10)` | NUMERIC（存文本，精确） |
| `[]const u8`（文本） | `text` | `TEXT` | `TEXT`；当键 / 唯一 `VARCHAR(255)`，`length` 可指定 | TEXT |
| 二进制（ORM 的 `@Column(.{ .store = .bytes })`） | `bytes` | `BYTEA`（写成 `\x` 十六进制，按 RowDescription 的类型解回字节） | `BLOB`（原样） | BLOB |
| `Date` / `DateTime` | `date` / `datetime` | `DATE` / `TIMESTAMPTZ` | `DATE` / `DATETIME`（存 UTC、不带时区） | ISO 文本 |
| `Uuid` | `uuid` | `UUID` | `CHAR(36)` | 文本 |
| 结构体、别的切片（JSON 列） | `text`（JSON） | `JSONB` | `JSON` | TEXT |
| 枚举 | `text`（成员名；读到不认识的名字是 `bad_value`） | TEXT | TEXT | TEXT |
| `distinct` 类型 | 同它底下的类型 | 同 | 同 | 同 |
| `?T` | `null_` | `NULL` | `NULL` | `NULL` |
| 值对象（嵌套结构体） | 展开成多列，列名带前缀 | 同 | 同 | 同 |

宽类型的取舍（自己定的）：
- `Value.big` 内联存 256 位的绝对值和符号（不分配：编译器生成的查询参数 `param(v)` 手里没有分配器）；256 位已经超过 MySQL `DECIMAL` 的上限。
- SQLite 没有比 `i64` 宽的整数：列不写类型（BLOB 亲和，值原样存；写 INTEGER / NUMERIC 的话大的文本会被转成 REAL 丢精度）。正数补零以后文本次序就是数的次序，
  整数又都排在文本前面，所以 `u64` 的大小比较、排序都对；**比 `i64` 还小的负数**存成文本、排在所有整数后面，和别的值比大小不对。
- `f80` / `f128` 要精确：PostgreSQL 的 `NUMERIC` 放得下它的范围和精度（无穷、NaN 要 PG 14 以上）；MySQL 的 `DOUBLE` 只有 f64 的精度、`DECIMAL` 放不下它的范围，
  MySQL 和 SQLite 存最短的十进制文本——**在 SQL 里比大小按文本比**，要按数比用 f64。
- 浮点的无穷、NaN：PostgreSQL 写出来是 `Infinity` / `NaN`，`std.core.fmt.parse_float` 不分大小写都认（同 Rust）。

解码规则：
1. **按位置解码**：SQL 里列的顺序就是 `Row` 字段展开后的顺序，不按列名查；
2. 类型对不上是 `type_mismatch`、放不进目标类型是 `out_of_range`、NULL 给了不可空的字段是 `null_value`、文本不是这个类型的写法是 `bad_value`（`sql/row.bsl`）；
3. 文本和字节的切片只在下一次 `next()` 之前有效，`collect` / `own` 时拷进分配器（同 SQLite 的 `sqlite3_column_text`）；
4. 默认规则用 ORM 的列属性覆盖：`@Column(.{ .name = "user_name", .store = .json / .bytes / .text / .int, .length = n, .unique = true })`。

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
