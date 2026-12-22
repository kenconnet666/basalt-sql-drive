//*
SCRAM-SHA-256 客户端（RFC 5802、7677；PostgreSQL 的认证）：不带通道绑定（"n,,"），用户名留空（PG 用启动消息里的 user）。

    var s = Scram.init(a, nonce);                     // nonce：客户端随机串（可打印字符，不含逗号）
    w.sasl_initial("SCRAM-SHA-256", s.first());       // AuthenticationSASL 之后
    try s.server_first(msg);                          // AuthenticationSASLContinue 的内容
    w.sasl_response(s.final(password));           // client-final-message
    try s.verify(msg);                                // AuthenticationSASLFinal 的内容：服务器的签名对得上才算完
*//

import std.core.collections.{List};
import std.core.mem;
import std.core.testing;
import std.core.base64;
import std.crypto.{Sha256, Hmac, Pbkdf2, timing_safe_eql};

pub const Scram = struct {
    a: mem.Allocator,
    client_first_bare: List(u8),
    server_first_msg: List(u8),
    out: List(u8),
    nonce_len: usize = 0, // 客户端 nonce 的长度（服务器的 r= 要以它开头）
    salt: [64]u8 = undefined,
    salt_len: usize = 0,
    iterations: u32 = 0,
    server_signature: [32]u8 = undefined,

    pub fn init(a: mem.Allocator, nonce: []const u8) Scram {
        var s = Scram{
            .a = a,
            .client_first_bare = List(u8).init(a),
            .server_first_msg = List(u8).init(a),
            .out = List(u8).init(a)
        };
        s.client_first_bare.append_slice("n=,r=");
        s.client_first_bare.append_slice(nonce);
        s.nonce_len = nonce.len;
        return s;
    }

    pub fn deinit(self: *Scram) void {
        self.client_first_bare.deinit();
        self.server_first_msg.deinit();
        self.out.deinit();
    }

    /// client-first-message："n,," 加上 bare 部分
    pub fn first(self: *Scram) []const u8 {
        self.out.items = self.out.items[0..0];
        self.out.append_slice("n,,");
        self.out.append_slice(self.client_first_bare.items);
        return self.out.items;
    }

    /// 服务器的第一条（r=合并的 nonce,s=盐的 base64,i=迭代次数）
    pub fn server_first(self: *Scram, msg: []const u8) !void {
        self.server_first_msg.append_slice(msg);
        var rest = msg;
        var combined: []const u8 = "";
        var salt_b64: []const u8 = "";
        var iters: []const u8 = "";
        while (rest.len != 0) {
            var end: usize = 0;
            while (end < rest.len and rest[end] != ',') : (end += 1) {}
            const part = rest[0..end];
            rest = if (end < rest.len) rest[end + 1 ..] else rest[end..];
            if (part.len < 2 or part[1] != '=') continue;
            if (part[0] == 'r') combined = part[2..];
            if (part[0] == 's') salt_b64 = part[2..];
            if (part[0] == 'i') iters = part[2..];
        }
        var at: usize = 0; // client-first-bare 里 ",r=" 后面就是客户端的 nonce
        while (at + 3 <= self.client_first_bare.items.len
                and self.client_first_bare.items[at .. at + 3] != ",r=") : (at += 1) {}
        const mine = self.client_first_bare.items[at + 3 ..];
        if (combined.len <= mine.len or combined[0..mine.len] != mine) return error.bad_nonce;
        self.salt_len = try base64.decode(self.salt[0..], salt_b64);
        var n: u32 = 0;
        for ch in iters {
            if (ch < '0' or ch > '9') return error.bad_iterations;
            n = n * 10 + (ch - '0') as u32;
        }
        if (n == 0) return error.bad_iterations;
        self.iterations = n;
        // 合并的 nonce 记在 out 里，final 要用
        self.out.items = self.out.items[0..0];
        self.out.append_slice(combined);
    }

    /// client-final-message："c=biws,r=…,p=…"（biws 是 "n,," 的 base64）
    pub fn final(self: *Scram, password: []const u8) []const u8 {
        const combined_len = self.out.items.len;
        var salted: [32]u8 = undefined;
        Pbkdf2(Sha256).derive(&salted, password, self.salt[0..self.salt_len], self.iterations);
        var client_key: [32]u8 = undefined;
        Hmac(Sha256).create(&client_key, "Client Key", &salted);
        const stored_key = Sha256.hash(&client_key);
        // AuthMessage = client-first-bare "," server-first "," client-final-without-proof
        var auth = List(u8).init(self.a);
        defer auth.deinit();
        auth.append_slice(self.client_first_bare.items);
        auth.push(',');
        auth.append_slice(self.server_first_msg.items);
        auth.append_slice(",c=biws,r=");
        auth.append_slice(self.out.items[0..combined_len]);
        var sig: [32]u8 = undefined;
        Hmac(Sha256).create(&sig, auth.items, &stored_key);
        var proof: [32]u8 = undefined;
        for i in [0..32) { proof[i] = client_key[i] ^ sig[i]; }
        var server_key: [32]u8 = undefined;
        Hmac(Sha256).create(&server_key, "Server Key", &salted);
        Hmac(Sha256).create(&self.server_signature, auth.items, &server_key);
        var b64: [64]u8 = undefined;
        const p = base64.encode(&b64, &proof);
        // 结果拼在 out 里
        var res = List(u8).init(self.a);
        defer res.deinit();
        res.append_slice("c=biws,r=");
        res.append_slice(self.out.items[0..combined_len]);
        res.append_slice(",p=");
        res.append_slice(p);
        self.out.items = self.out.items[0..0];
        self.out.append_slice(res.items);
        return self.out.items;
    }

    /// 服务器最后一条（v=签名的 base64）：对不上就是 error.server_signature_mismatch
    pub fn verify(self: *Scram, msg: []const u8) !void {
        if (msg.len < 2 or msg[0] != 'v' or msg[1] != '=') return error.bad_server_final;
        var got: [64]u8 = undefined;
        const n = try base64.decode(got[0..], msg[2..]);
        if (n != 32 or !timing_safe_eql(got[0..32], self.server_signature[0..])) return error.server_signature_mismatch;
    }
};

// RFC 7677 第 3 节的例子（用户名在这里是 "user"，我们留空，所以 client-first-bare 不同：
// 用同一组 nonce / 盐 / 迭代次数核对 PBKDF2 和证明的算法，下面 RFC 里的完整例子也照它的 bare 写）
test "SCRAM-SHA-256：RFC 7677 的例子" {
    var s = Scram.init(testing.allocator(), "rOprNGfwEbeRWgbNEkqO");
    defer s.deinit();
    // RFC 的 client-first-bare 是 n=user,r=…；这里换成它，其余照旧
    s.client_first_bare.items = s.client_first_bare.items[0..0];
    s.client_first_bare.append_slice("n=user,r=rOprNGfwEbeRWgbNEkqO");
    try s.server_first("r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096");
    const f = s.final("pencil");
    try #expect(f == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=");
    try s.verify("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=");
    s.verify("v=7rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=") catch |e| {
        try #expect(e == error.server_signature_mismatch);
        return;
    };
    try #expect(false);
}
