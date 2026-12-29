//*
sql：数据库驱动的统一抽象（这个仓库的另外三个包 sqlite / postgres / mysql 是具体的驱动）。

- 契约：`Conn`、`Rows` 两个接口和 `Exec`（conn.bsl）；照契约写的通用用法 `all` / `one` / `exec`；
- 参数：`Value`、`value_of`、文本协议的 `texts`、结果里文本的拷贝 `own`（value.bsl）；
- 一行结果怎么变成 basalt 的值：`decode` / `decode_owned`（文本拷进分配器）/ `decode_keyed` / `Keyed` / `decode_keyed2_owned` / `Keyed2`（两层的嵌套投影） / `read_column` / `parse_text`，用户类型的钩子 DbType / from_db / to_db（row.bsl）；
- 连接串的公共部分 `parse_count`、`dial`（url.bsl），连接池 `Pool`（pool.bsl）；
- 语句限时、取消：`Limit`、`Canceler`（wire.bsl，网络驱动共用的收发也在那里）。

只用一个数据库时直接用那个驱动自己的 API；跟数据库无关的代码（basalt-query 的 ORM、迁移）照契约写泛型（`where C: sql.Conn`）。
*//

pub import .conn.{Conn, Rows, Exec, Grid, all, one, exec, grid};
pub import .value.{Value, Kind, Big, BoolText, value_of, value_in, texts, own, Many, is_decimal, plain_utc, hex_text};
pub import .row.{
    decode, decode_owned, decode_keyed, decode_keyed_owned, decode_keyed2_owned, Keyed, Keyed2, read_column, parse_text
};
pub import .url.{parse_count, dial};
pub import .pool.{Pool};
pub import .wire.{Canceler, Limit, Watch, Wire};
