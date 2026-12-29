# basalt-sql-drive

[basalt](https://github.com/kenconnet666/basalt) 语言的 SQL 数据库驱动：一个仓库、一个工作区、四个包。

| 包 | 目录 | 内容 |
|---|---|---|
| `sql` | `sql/` | 统一抽象：驱动的契约（`Conn` / `Rows` / `Exec`）和照契约写的通用用法、参数值、按位置解码成结构体和类型钩子、连接串的公共部分、连接池 |
| `sqlite` | `sqlite/` | SQLite（直接调 C 的 amalgamation）：`Db` / `Stmt`、语句缓存、事务、打开选项 |
| `postgres` | `postgres/` | PostgreSQL（纯 basalt 的线协议 v3）：SCRAM / md5 认证、TLS、扩展查询、语句缓存、事务、连接串 |
| `mysql` | `mysql/` | MySQL（纯 basalt 的协议）：caching_sha2（含 RSA）/ native 认证、TLS、预备语句、语句缓存、事务、连接串 |

只用一个数据库时直接用那个驱动：

```zig
var conn = try postgres.connect_url(a, io.blocking(), "postgres://u:p@localhost/app?sslmode=require");
defer conn.close();
var r = try conn.query_args("select name from users where id = $1", .{id});
```

跟数据库无关的代码照契约写泛型（basalt-query 的 ORM 就是这样），编译期按具体的驱动展开：

```zig
fn names(a: mem.Allocator, conn: *$C) ![][]const u8 where C: sql.Conn {
    return sql.all(a, conn, "select name from users", &.{}, []const u8);
}
```

不知道结果长什么样时（查询工具、导出、给模型看的）用 `sql.grid`：列名和一行行的 `sql.Value`，各列照数据库的类型是哪一种值，能直接打印、写成 JSON；
流着读的自己 `rows.column(sql.Value, i)`、`rows.column_name(i)`：

```zig
const g = try sql.grid(a, conn, "select * from users", &.{}, 100);   // 最多 100 行，g.more 是后面还有
for row in g.rows { for v in row { io.print($"{v}\t"); } io.println(""); }
```

设计在 [docs/design.md](docs/design.md)；各驱动的进度在 `sqlite/docs/plan.md`、`postgres/docs/plan.md`、`mysql/docs/plan.md`。
三个驱动原来各是一个仓库（basalt-sqlite / basalt-postgres / basalt-mysql），历史经 `git subtree` 并进来了。

在仓库根 `basalt test` 跑全部包；PostgreSQL、MySQL 的测试连本机的测试容器（`127.0.0.1:55432`、`53306`，用户 / 密码 / 库都是 `basalt`），连不上就跳过。

Apache-2.0
