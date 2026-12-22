//*
一条语句最多跑多久、怎么让它停下，和网络驱动（postgres / mysql）共用的连接收发。

    var stop = sql.Canceler{};                                   // 交给别的线程：stop.cancel()
    conn.set_limit(.{ .within_ms = 2000, .canceler = &stop });   // 之后的 execute / cursor 都照它，直到再设
    conn.execute(…) catch |e| …                                  // error.timed_out、error.canceled

从语句发出去算到读完（游标：到最后一行；用的人两行之间磨蹭的时间也算）。停是真的叫服务器停，不是这边不等了：读结果的线程自己看着时间和
Canceler（最多 20 ms 看一次），到了就由它另开一条连接发取消请求，再把这条语句的回复读完——所以停完连接照常能用，也不会误停下一条语句
（别的线程直接发取消请求的话，可能到得晚，停的是后一条）。服务器 5 秒还不理：这条连接不再用（之后的操作报 connection_closed）。
事务的控制语句（command）不受限制：被停下的事务照样能回滚。
*//

import std.core.mem;
import std.core.time;
import std.core.io.{Reader, Writer};
import std.io;

/// 取消的开关：任何线程都能 cancel()；看着它的语句停下、报 error.canceled，还没发的直接报
pub const Canceler = struct {
    word: u32 = 0,

    pub fn cancel(self: *Canceler) void {
        #atomic_store(&self.word, 1, .release);
    }

    pub fn is_canceled(self: *const Canceler) bool {
        return #atomic_load(&self.word, .acquire) != 0;
    }
};

pub const Limit = struct {
    within_ms: u32 = 0, // 一条语句最多跑多久；0 是不限
    canceler: ?*const Canceler = null,
};

/// 正在跑的这条语句到没到该停的时候（驱动用）
pub const Watch = struct {
    limit: Limit = .{},
    active: bool = false,
    started: time.Instant = .{ .ns = 0 },
    why: ?anyerror = null, // 已经叫它停了：为什么

    /// 语句开始：已经取消了的直接报，什么都不发
    pub fn begin(self: *Watch) !void {
        self.why = null;
        self.active = self.limit.within_ms != 0 or self.limit.canceler != null;
        if (!self.active) return;
        if (self.limit.canceler) |c| {
            if (c.is_canceled()) {
                self.active = false;
                return error.canceled;
            }
        }
        self.started = time.Instant.now();
    }

    pub fn off(self: *Watch) void {
        self.active = false;
        self.why = null;
    }

    /// 该停了：记下原因、给 true
    pub fn due(self: *Watch) bool {
        if (self.limit.canceler) |c| {
            if (c.is_canceled()) self.why = error.canceled;
        }
        if (self.why == null and self.limit.within_ms != 0 and self.left().ns == 0) self.why = error.timed_out;
        return self.why != null;
    }

    // 离到点还有多久
    fn left(self: *const Watch) time.Duration {
        return .{ .ns = time.Duration.from_ms(self.limit.within_ms).ns -| self.started.elapsed().ns };
    }

    // 下次什么时候再看
    fn step(self: *const Watch) time.Duration {
        const tick = time.Duration.from_ms(20);
        if (self.limit.within_ms == 0) return tick;
        const d = self.left();
        return if (self.limit.canceler != null and d.ns > tick.ns) tick else d;
    }
};

const grace = time.Duration{ .ns = 5_000_000_000 }; // 叫停以后最多再等服务器多久

/// 网络驱动的连接收发（Token 是那个驱动的取消令牌，要有 cancel(a, io)）；当 io.Reader / io.Writer 交给 TLS
pub fn Wire(Token: type) type {
    return struct {
        a: mem.Allocator,
        io: io.Io,
        sock: io.TcpStream,
        watch: Watch = .{},
        token: ?Token = null, // 登录以后才有
        stopped: time.Instant = .{ .ns = 0 },
        lost: bool = false, // 叫停以后服务器没有回应：回复对不上了，不再用

        /// 收一些；0 是对方关了
        pub fn read(self: *Self, buf: []u8) !usize {
            if (self.lost) return error.connection_closed;
            if (!self.watch.active) return self.sock.read(self.io, buf);
            while (true) {
                if (self.watch.why == null and self.watch.due()) {
                    self.stopped = time.Instant.now();
                    if (self.token) |t| t.cancel(self.a, self.io) catch {}; // 发不出去：等到 grace 为止
                }
                const d = if (self.watch.why == null) self.watch.step()
                    else time.Duration{ .ns = grace.ns -| self.stopped.elapsed().ns };
                return self.sock.read_within(self.io, buf, d) catch |e| {
                    if (e != error.timed_out) return e;
                    const why = self.watch.why ?? continue;
                    if (d.ns != 0) continue;
                    self.lost = true;
                    return why;
                };
            }
        }

        pub fn write(self: *Self, data: []const u8) !void {
            if (self.lost) return error.connection_closed;
            return self.sock.write_all(self.io, data);
        }

        pub fn reader(self: *Self) Reader {
            return self as Reader;
        }

        pub fn writer(self: *Self) Writer {
            return self as Writer;
        }
    };
}

test "Watch：没有限制时不看；已经取消的开始就报；到点报 timed_out；取消先于超时" {
    var w = Watch{};
    try w.begin();
    try #expect(!w.active);
    var stop = Canceler{};
    w.limit = .{ .within_ms = 60000, .canceler = &stop };
    try w.begin();
    try #expect(w.active and !w.due());
    stop.cancel();
    try #expect(w.due() and w.why.! == error.canceled);
    if (w.begin()) |_| try #expect(false) else |e| try #expect(e == error.canceled and !w.active);
    w.limit = .{ .within_ms = 1 };
    try w.begin();
    w.started = .{ .ns = w.started.ns - 2000000 };
    try #expect(w.due() and w.why.! == error.timed_out);
}
