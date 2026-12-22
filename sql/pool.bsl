//*
连接池：一个固定上限的连接集合，多个线程轮流借用（acquire / release），连不够时等。
C 是连接类型（要有 close）；O 是连接的参数（地址、用户……）；connect(a, o) 造一个新连接。
    var pool = sql.Pool(postgres.Conn, MyOpts).init(a, 4, opts, connect_fn);
    defer pool.deinit();
    var h = try pool.acquire();        // 借；用完 release，或者 defer h.release()
    defer h.release();
    var r = try h.conn().query("select 1");
借出空闲的连接前查它还活着没有（照 pgx：空闲超过 ping_after_ms，默认 1 秒，且 C 有 ping 方法时发一次 ping，
失败就关掉、换下一个或新连一个）；借出去的连接出了错，调用的人用 h.discard() 丢掉它（池里的名额让出来，下次借到新的）。
*//

import std.core.mem;
import std.core.collections.{List};
import std.thread.sync.{Mutex, Condition};
import std.core.time;

pub fn Pool(C: type, O: type) type {
    return struct {
        a: mem.Allocator,
        max: usize,
        opts: O,
        connect: *const fn (mem.Allocator, O) !C,
        mutex: Mutex = .{},
        cond: Condition = .{},
        idle: List(Idle),
        total: usize = 0, // 已经造出来的（空闲的加借出去的）
        ping_after_ms: u64 = 1000, // 空闲超过这么久的连接借出前先 ping（0：每次都 ping）

        const Idle = struct { c: *C, since: time.Instant };

        pub const Handle = struct {
            pool: *Pool(C, O),
            c: *C,

            pub fn conn(self: *Handle) *C {
                return self.c;
            }

            /// 还回去
            pub fn release(self: *Handle) void {
                self.pool.put_back(self.c);
            }

            /// 这个连接坏了：关掉、不还，让出名额
            pub fn discard(self: *Handle) void {
                self.pool.drop(self.c);
            }
        };

        pub fn init(a: mem.Allocator, max: usize, opts: O, connect: *const fn (mem.Allocator, O) !C) Pool(C, O) {
            return .{ .a = a, .max = max, .opts = opts, .connect = connect, .idle = List(Idle).init(a) };
        }

        /// 关掉所有空闲的连接（借出去的要先还）
        pub fn deinit(self: *Pool(C, O)) void {
            for e in self.idle.items {
                e.c.close();
                mem.destroy(self.a, e.c);
            }
            self.idle.deinit();
        }

        /// 借一个：有空闲的就用；没到上限就新连一个；到了上限就等别人还
        pub fn acquire(self: *Pool(C, O)) !Handle {
            var g = self.mutex.lock();
            while (true) {
                if (self.idle.items.len > 0) {
                    const e = self.idle.pop().!;
                    g.deinit();
                    if (alive(self, e)) return .{ .pool = self, .c = e.c };
                    self.drop(e.c); // 断了的：关掉、让出名额，再来一遍（下一个空闲的，或者新连）
                    g = self.mutex.lock();
                    continue;
                }
                if (self.total < self.max) {
                    self.total += 1; // 先占名额，连的时候不拿着锁
                    g.deinit();
                    const c = mem.create(self.a, C);
                    c.* = self.connect(self.a, self.opts) catch |e| {
                        mem.destroy(self.a, c);
                        self.drop_slot();
                        return e;
                    };
                    return .{ .pool = self, .c = c };
                }
                self.cond.wait(&g);
            }
        }

        /// 现在池里有几个连接（空闲的加借出去的）
        pub fn size(self: *Pool(C, O)) usize {
            var g = self.mutex.lock();
            defer g.deinit();
            return self.total;
        }

        // 空闲的连接还活着没有：C 没有 ping、刚还回来不久的不查
        fn alive(self: *Pool(C, O), e: Idle) bool {
            if (!#has_method(C, "ping")) return true;
            if (self.ping_after_ms > 0 and e.since.elapsed().ms() < self.ping_after_ms) return true;
            e.c.ping() catch return false;
            return true;
        }

        fn put_back(self: *Pool(C, O), c: *C) void {
            if (#has_method(C, "set_limit")) c.set_limit(.{}); // 借的人设的限时、取消的开关不留给下一个
            var g = self.mutex.lock();
            self.idle.push(.{ .c = c, .since = time.Instant.now() });
            g.deinit();
            self.cond.signal();
        }

        fn drop(self: *Pool(C, O), c: *C) void {
            c.close();
            mem.destroy(self.a, c);
            self.drop_slot();
        }

        fn drop_slot(self: *Pool(C, O)) void {
            var g = self.mutex.lock();
            self.total -= 1;
            g.deinit();
            self.cond.signal();
        }
    };
}
