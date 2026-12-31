import std.core.testing;
import std.core.mem;
import std.core.atomic.{Atomic};
import std.thread;
import std.io;

// 假连接：记下造了几个、关了几个（计数器每个测试自己一份：测试是并行跑的）
const Counts = struct { made: u32 = 0, closed: u32 = 0 };

const Fake = struct {
    id: u32,
    counts: *Counts,

    pub fn close(self: *Fake) void {
        self.counts.closed += 1;
    }
};

fn connect(a: mem.Allocator, counts: *Counts) !Fake {
    _ = a;
    counts.made += 1;
    return .{ .id = counts.made, .counts = counts };
}

test "连接池：先用空闲的、到上限不再造、还回去能再借、deinit 关掉全部" {
    var counts = Counts{};
    try reuse_idle(&counts);
    try #expect(counts.closed == 2); // deinit 关掉全部
}

fn reuse_idle(counts: *Counts) !void {
    var pool = Pool(Fake, *Counts).init(testing.allocator(), 2, counts, connect);
    defer pool.deinit();
    var h1 = try pool.acquire();
    var h2 = try pool.acquire();
    try #expect(counts.made == 2 and pool.size() == 2 and h1.conn().id != h2.conn().id);
    h1.release();
    var h3 = try pool.acquire(); // 借到刚还的那个，不造新的
    try #expect(counts.made == 2 and h3.conn().id == 1);
    h3.release();
    h2.release();
}

test "连接池：坏连接 discard 以后名额让出来，下次借到新的" {
    var counts = Counts{};
    var pool = Pool(Fake, *Counts).init(testing.allocator(), 1, &counts, connect);
    defer pool.deinit();
    var h = try pool.acquire();
    h.discard();
    try #expect(counts.closed == 1 and pool.size() == 0);
    var h2 = try pool.acquire();
    try #expect(counts.made == 2);
    h2.release();
}

// 会断的假连接：dead 的 ping 失败
const Pingable = struct {
    id: u32,
    counts: *Counts,
    dead: bool = false,

    pub fn close(self: *Pingable) void {
        self.counts.closed += 1;
    }

    pub fn ping(self: *Pingable) !void {
        if (self.dead) return error.connection_reset;
    }
};

fn connect_pingable(a: mem.Allocator, counts: *Counts) !Pingable {
    _ = a;
    counts.made += 1;
    return .{ .id = counts.made, .counts = counts };
}

test "连接池：空闲的连接借出前 ping，断了的关掉换新的" {
    var counts = Counts{};
    var pool = Pool(Pingable, *Counts).init(testing.allocator(), 1, &counts, connect_pingable);
    defer pool.deinit();
    pool.ping_after_ms = 0; // 每次都查
    var h = try pool.acquire();
    h.release();
    var h2 = try pool.acquire(); // 活着：还是那个
    try #expect(h2.conn().id == 1 and counts.made == 1);
    h2.conn().dead = true;
    h2.release();
    var h3 = try pool.acquire(); // 断了：关掉、新连一个
    try #expect(h3.conn().id == 2 and counts.closed == 1 and pool.size() == 1);
    h3.release();
}

const Shared = struct {
    pool: *Pool(Fake, *Counts),
    in_use: Atomic(u32),
    peak: Atomic(u32),
    done: Atomic(u32),
};

fn worker(s: *Shared) void {
    for _ in [0..20) {
        var h = s.pool.acquire() catch return;
        const now = s.in_use.fetch_add(1, .seq_cst) + 1;
        _ = s.peak.fetch_max(now, .seq_cst);
        _ = s.in_use.fetch_sub(1, .seq_cst);
        h.release();
        _ = s.done.fetch_add(1, .seq_cst);
    }
}

test "连接池：8 个线程抢 2 个名额，同时在用的不超过 2、每次都借得到" {
    var counts = Counts{};
    try contend(&counts);
    try #expect(counts.closed == counts.made); // deinit 关掉全部
}

fn contend(counts: *Counts) !void {
    var pool = Pool(Fake, *Counts).init(testing.allocator(), 2, counts, connect);
    defer pool.deinit();
    var s = Shared{
        .pool = &pool,
        .in_use = Atomic(u32).init(0),
        .peak = Atomic(u32).init(0),
        .done = Atomic(u32).init(0)
    };
    var ts: [8]thread.Thread(void) = undefined;
    for i in [0..8) {
        ts[i] = try thread.spawn(testing.allocator(), .{}, worker, .{&s});
    }
    for i in [0..8) {
        ts[i].join();
    }
    try #expect(s.done.load(.seq_cst) == 160);
    try #expect(s.peak.load(.seq_cst) <= 2);
    try #expect(pool.size() <= 2);
}

test "连接池在事件循环里：借不到的让出协程、先来先得，拿着的还得了；能限时、能取消，坏的让出来的名额也给等着的" {
    var counts = Counts{};
    var pool = Pool(Fake, *Counts).init(testing.allocator(), 2, &counts, connect);
    defer pool.deinit();
    try io.run(|fs| => {
        const a = testing.allocator();
        var order: [12]u32 = undefined;
        var n: Atomic(u32) = .init(0);
        var g = io.Group.init(fs, a);
        defer g.deinit();
        const p = &pool;
        const at = &n;
        const out = &order;
        for i in [0 .. (12 as u32)) {
            try g.spawn(|turn: u32| => {
                var h = try p.acquire();
                out[at.fetch_add(1, .relaxed)] = turn;
                try fs.sleep(.from_ms(1));
                if (turn == 3) h.discard() else h.release();
            }, .{i});
        }
        try g.join();
        for x, i in order, [0..) { try #expect(x == i); }
        try #expect(counts.made == 3 and counts.closed == 1 and pool.size() == 2);

        var h1 = try pool.acquire();
        var h2 = try pool.acquire();
        try #expect_error(error.timed_out, pool.acquire_within(.from_ms(5)));
        var late = io.Group.init(fs, a);
        defer late.deinit();
        try late.spawn(|| => { try #expect_error(error.canceled, p.acquire()); });
        try fs.sleep(.from_ms(2));
        late.cancel();
        try late.join();
        h1.release();
        h2.release();
        try #expect(pool.size() == 2 and pool.idle.items.len == 2);
    });
}
