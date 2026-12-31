//*
连接池：一个固定上限的连接集合，多个协程、多个线程轮流借用（acquire / release），连不够时等——在事件循环里等的让出协程
（拿着连接的那几个多半就在同一个循环上，睡线程的话谁也还不了），先来的先得，能取消、能限时（acquire_within）。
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
import std.thread.sync.{Mutex};
import std.core.time;
import std.io;

pub fn Pool(C: type, O: type) type {
    return struct {
        a: mem.Allocator,
        max: usize,
        opts: O,
        connect: *const fn (mem.Allocator, O) !C,
        mutex: Mutex = .{},
        idle: List(Idle),
        first: ?*Waiter = null, // 等着的，先来的在前；有人等时没有空闲的
        last: ?*Waiter = null,
        total: usize = 0, // 已经造出来的（空闲的加借出去的）
        ping_after_ms: u64 = 1000, // 空闲超过这么久的连接借出前先 ping（0：每次都 ping）

        const Idle = struct { c: *C, since: time.Instant };

        // 一个等着的，放在它自己的栈上。还的人直接把连接（或者让出来的名额：c 是 null）交到它手里再叫醒它
        const Waiter = struct {
            io: io.Io, // 从哪个循环（或者线程）来的，叫醒要经它
            ready: u32 = 0,
            c: ?*C = null,
            next: ?*Waiter = null,
        };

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

        /// 借一个：有空闲的就用；没到上限就新连一个；到了上限就等别人还。等的时候所在的协程被取消了是 error.canceled
        pub fn acquire(self: *Pool(C, O)) !Handle {
            return self.take(null);
        }

        /// 同 acquire，等别人还最多等 d：到时间是 error.timed_out（连上一个新的要多久不算在里面）
        @also_called("try_acquire_for", "acquire_timeout", "get_timeout", "acquire_with_timeout")
        pub fn acquire_within(self: *Pool(C, O), d: time.Duration) !Handle {
            return self.take(d);
        }

        fn take(self: *Pool(C, O), limit: ?time.Duration) !Handle {
            const began = time.Instant.now();
            while (true) {
                var g = self.mutex.lock();
                if (self.idle.items.len > 0) {
                    const e = self.idle.pop().!;
                    g.deinit();
                    if (alive(self, e)) return .{ .pool = self, .c = e.c };
                    self.drop(e.c); // 断了的：关掉、让出名额，再来一遍（下一个空闲的，或者新连）
                    continue;
                }
                if (self.total < self.max) {
                    self.total += 1; // 先占名额，连的时候不拿着锁
                    g.deinit();
                    return self.connected();
                }
                var w = Waiter{ .io = io.current() };
                self.queue(&w);
                g.deinit();
                try self.wait_for(&w, if (limit) |d| .from_ns(d.ns -| began.elapsed().ns) else null);
                const c = w.c ?? return self.connected(); // 给的是名额
                return .{ .pool = self, .c }; // 刚还回来的，不用查
            }
        }

        // 名额已经占好了：连一个；连不上把名额让出去
        fn connected(self: *Pool(C, O)) !Handle {
            const c = mem.create(self.a, C);
            c.* = self.connect(self.a, self.opts) catch |e| {
                mem.destroy(self.a, c);
                self.drop_slot();
                return e;
            };
            return .{ .pool = self, .c };
        }

        // 等到手里有东西；到时间、被取消就从队里出来——正好这时给到手了的，转给下一个
        fn wait_for(self: *Pool(C, O), w: *Waiter, limit: ?time.Duration) !void {
            const began = time.Instant.now();
            while (#atomic_load(&w.ready, .acquire) == 0) {
                const left: ?time.Duration = if (limit) |d| .from_ns(d.ns -| began.elapsed().ns) else null;
                const late = if (left) |d| d.ns == 0 else false;
                const stop = late or w.io.perform(.{
                    .futex_wait = .{ .addr = &w.ready, .expect = 0, .cancelable = true, .within = left }
                }).is_canceled();
                if (!stop) continue;
                if (self.leave(w)) return if (late) error.timed_out else error.canceled;
                if (late) return; // 刚好给到了
                if (w.c) |c| self.put_back(c) else self.drop_slot();
                return error.canceled;
            }
        }

        // 排到队尾；wait_for 回来以前一定出了队。拿着锁调
        fn queue(self: *Pool(C, O), w: *Waiter) void {
            if (self.last) |x| x.next = w else self.first = w;
            self.last = w;
        }

        // 不等了：还在队里的摘掉给 true；已经给了它的是 false
        fn leave(self: *Pool(C, O), w: *Waiter) bool {
            var g = self.mutex.lock();
            defer g.deinit();
            var before: ?*Waiter = null;
            var at = self.first;
            while (at) |x| {
                if (x == w) {
                    if (before) |b| b.next = w.next else self.first = w.next;
                    if (self.last == w) self.last = before;
                    return true;
                }
                before = x;
                at = x.next;
            }
            return false;
        }

        // 等着的头一个，出队；没人等是 null。拿着锁调
        fn next_waiter(self: *Pool(C, O)) ?*Waiter {
            const w = self.first ?? return null;
            self.first = w.next;
            if (self.first == null) self.last = null;
            return w;
        }

        // 交到它手里（c 是 null：一个名额）、叫醒它
        fn hand(w: *Waiter, c: ?*C) void {
            const theirs = w.io; // 叫醒以后它的栈可能就没了
            w.c = c;
            #atomic_store(&w.ready, 1, .release);
            theirs.futex_wake(&w.ready, true);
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
            const w = self.next_waiter();
            if (w == null) self.idle.push(.{ .c, .since = time.Instant.now() });
            g.deinit();
            if (w) |x| hand(x, c);
        }

        fn drop(self: *Pool(C, O), c: *C) void {
            c.close();
            mem.destroy(self.a, c);
            self.drop_slot();
        }

        fn drop_slot(self: *Pool(C, O)) void {
            var g = self.mutex.lock();
            const w = self.next_waiter();
            if (w == null) self.total -= 1; // 有人等的话名额转给它
            g.deinit();
            if (w) |x| hand(x, null);
        }
    };
}
