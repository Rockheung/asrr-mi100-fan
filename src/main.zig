//! mi100-fan: ASRock Rack X470D4U2-2T(AST2500 BMC)에서 MI100 블로워(FAN4)를 제어한다.
//! /dev/ipmi0 ioctl로 BMC OEM 명령(0x3a)을 직접 호출하므로 ipmitool이 필요 없다.
const std = @import("std");
const linux = std.os.linux;

// ───────────────────────── 저수준 파일 I/O ─────────────────────────
fn cstr(buf: []u8, s: []const u8) ![:0]u8 {
    if (s.len + 1 > buf.len) return error.PathTooLong;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn readFile(path: []const u8, buf: []u8) ?[]const u8 {
    var pb: [192]u8 = undefined;
    const p = cstr(&pb, path) catch return null;
    const fd = linux.open(p.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return std.mem.trim(u8, buf[0..n], " \n\r\t");
}

fn writeFile(path: []const u8, data: []const u8) !void {
    var pb: [192]u8 = undefined;
    const p = try cstr(&pb, path);
    const fd = linux.open(p.ptr, .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.WriteFailed;
    defer _ = linux.close(@intCast(fd));
    const n = linux.write(@intCast(fd), data.ptr, data.len);
    if (linux.errno(n) != .SUCCESS) return error.WriteFailed;
}

fn out(comptime fmt: []const u8, args: anytype) void {
    var b: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    _ = linux.write(1, s.ptr, s.len);
}

fn sleepMs(ms: u32) void {
    const ts = linux.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = linux.nanosleep(&ts, null);
}

fn nowSec() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return ts.sec;
}

// ───────────────────────── IPMI (/dev/ipmi0) ─────────────────────────
const IpmiAddr = extern struct { addr_type: i32, channel: i16, lun: u8 };
const IpmiMsg = extern struct { netfn: u8, cmd: u8, data_len: u16, data: ?[*]u8 };
const IpmiReq = extern struct { addr: *const IpmiAddr, addr_len: u32, msgid: i64, msg: IpmiMsg };
const IpmiRecv = extern struct { recv_type: i32, addr: *IpmiAddr, addr_len: u32, msgid: i64, msg: IpmiMsg };

fn ioc(dir: u32, nr: u32, size: usize) u32 {
    return (dir << 30) | (@as(u32, @intCast(size)) << 16) | (@as(u32, 'i') << 8) | nr;
}
const SEND = ioc(2, 13, @sizeOf(IpmiReq)); // IPMICTL_SEND_COMMAND  = _IOR
const RECV = ioc(3, 11, @sizeOf(IpmiRecv)); // IPMICTL_RECEIVE_MSG_TRUNC = _IOWR

var ipmi_fd: i32 = -1;

fn ipmiOpen() !void {
    if (ipmi_fd >= 0) return;
    const fd = linux.open("/dev/ipmi0", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.NoIpmiDevice;
    ipmi_fd = @intCast(fd);
}

/// 요청을 보내고 완료코드 뒤의 응답 데이터를 resp에 채워 길이를 돌려준다.
fn ipmi(netfn: u8, cmd: u8, data: []const u8, resp: []u8) !usize {
    try ipmiOpen();
    var addr = IpmiAddr{ .addr_type = 0x0c, .channel = 0xf, .lun = 0 };
    var d: [32]u8 = undefined;
    @memcpy(d[0..data.len], data);
    var req = IpmiReq{ .addr = &addr, .addr_len = @sizeOf(IpmiAddr), .msgid = 1, .msg = .{ .netfn = netfn, .cmd = cmd, .data_len = @intCast(data.len), .data = &d } };
    if (linux.errno(linux.ioctl(ipmi_fd, SEND, @intFromPtr(&req))) != .SUCCESS) return error.IpmiSend;
    var pfd = [1]linux.pollfd{.{ .fd = ipmi_fd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&pfd, 1, 3000) != 1) return error.IpmiTimeout;
    var raddr: IpmiAddr = undefined;
    var rb: [64]u8 = undefined;
    var rcv = IpmiRecv{ .recv_type = 0, .addr = &raddr, .addr_len = @sizeOf(IpmiAddr), .msgid = 0, .msg = .{ .netfn = 0, .cmd = 0, .data_len = rb.len, .data = &rb } };
    if (linux.errno(linux.ioctl(ipmi_fd, RECV, @intFromPtr(&rcv))) != .SUCCESS) return error.IpmiRecv;
    if (rcv.msg.data_len < 1 or rb[0] != 0) return error.IpmiCompletion;
    const n = @min(rcv.msg.data_len - 1, resp.len);
    @memcpy(resp[0..n], rb[1 .. 1 + n]);
    return n;
}

const OEM = 0x3a;
const Vec = [16]u8;
fn getVec(cmd: u8) !Vec {
    var v: Vec = undefined;
    if (try ipmi(OEM, cmd, &.{}, &v) != 16) return error.IpmiShort;
    return v;
}
fn getDuty() !Vec { return getVec(0xd7); }
fn getMode() !Vec { return getVec(0xd9); }
fn setVec(cmd: u8, v: Vec) !void { var r: [4]u8 = undefined; _ = try ipmi(OEM, cmd, &v, &r); }

/// n번(1~6) 팬을 Manual duty%로 설정. 나머지 팬의 모드와 듀티는 그대로 둔다.
fn setFan(n: usize, duty: u8) !void {
    var du = try getDuty();
    var mo = try getMode();
    du[n - 1] = duty;
    mo[n - 1] = 1;
    try setVec(0xd6, du);
    try setVec(0xd8, mo);
}
fn autoFan(n: ?usize) !void {
    var mo = try getMode();
    if (n) |i| mo[i - 1] = 0 else mo = @splat(0);
    try setVec(0xd8, mo);
}
fn fanRpm(n: usize) ?u32 {
    var r: [8]u8 = undefined;
    const sensor: u8 = if (n == 1) 0x60 else @intCast(0x60 + n); // 센서 번호: 60h, 62h~66h (61h 없음)
    const got = ipmi(0x04, 0x2d, &.{sensor}, &r) catch return null;
    if (got < 1 or r[0] == 0) return null;
    return @as(u32, r[0]) * 100; // 센서 변환식 M=100 (ipmitool 값과 대조 확인)
}

// ───────────────────────── GPU sysfs ─────────────────────────
const Card = struct { dev: [64]u8, dev_len: usize, hw: [96]u8, hw_len: usize };
var cards: [4]Card = undefined;
var ncards: usize = 0;

fn find() void {
    var i: u8 = 0;
    while (i < 10 and ncards < cards.len) : (i += 1) {
        var p: [96]u8 = undefined;
        var b: [32]u8 = undefined;
        const dp = std.fmt.bufPrint(&p, "/sys/class/drm/card{d}/device", .{i}) catch continue;
        var q: [128]u8 = undefined;
        const idp = std.fmt.bufPrint(&q, "{s}/device", .{dp}) catch continue;
        const id = readFile(idp, &b) orelse continue;
        if (!std.mem.eql(u8, id, "0x738c")) continue;
        var h: u8 = 0;
        while (h < 16) : (h += 1) {
            var hp: [128]u8 = undefined;
            const hwp = std.fmt.bufPrint(&hp, "{s}/hwmon/hwmon{d}", .{ dp, h }) catch continue;
            var tp: [160]u8 = undefined;
            const t = std.fmt.bufPrint(&tp, "{s}/temp2_input", .{hwp}) catch continue;
            if (readFile(t, &b) == null) continue;
            var c = &cards[ncards];
            @memcpy(c.dev[0..dp.len], dp);
            c.dev_len = dp.len;
            @memcpy(c.hw[0..hwp.len], hwp);
            c.hw_len = hwp.len;
            ncards += 1;
            break;
        }
    }
}
fn num(path: []const u8) f64 {
    var b: [32]u8 = undefined;
    const s = readFile(path, &b) orelse return 0;
    return @as(f64, @floatFromInt(std.fmt.parseInt(i64, s, 10) catch 0));
}
fn hwNum(c: *const Card, name: []const u8) f64 {
    var p: [160]u8 = undefined;
    return num(std.fmt.bufPrint(&p, "{s}/{s}", .{ c.hw[0..c.hw_len], name }) catch return 0);
}
fn setClocks(s: []const u8) void {
    for (cards[0..ncards]) |*c| {
        var p: [160]u8 = undefined;
        const f = std.fmt.bufPrint(&p, "{s}/pp_dpm_sclk", .{c.dev[0..c.dev_len]}) catch continue;
        writeFile(f, s) catch {};
    }
}
fn applyLimits(cap_w: u32, clk0: []const u8) void {
    for (cards[0..ncards]) |*c| {
        var p: [160]u8 = undefined;
        if (std.fmt.bufPrint(&p, "{s}/power_dpm_force_performance_level", .{c.dev[0..c.dev_len]})) |f| writeFile(f, "manual") catch {} else |_| {}
        var q: [160]u8 = undefined;
        var v: [24]u8 = undefined;
        if (std.fmt.bufPrint(&q, "{s}/power1_cap", .{c.hw[0..c.hw_len]})) |f| {
            if (std.fmt.bufPrint(&v, "{d}", .{@as(u64, cap_w) * 1_000_000})) |s| writeFile(f, s) catch {} else |_| {}
        } else |_| {}
    }
    setClocks(clk0);
}
/// 제어 기준값: 두 카드 접합부와 (HBM+6) 중 최댓값. HBM 임계(94)가 접합부(100)보다 6 낮아 여유를 맞춘다.
fn metric() f64 {
    var m: f64 = 0;
    for (cards[0..ncards]) |*c| m = @max(m, @max(hwNum(c, "temp2_input"), hwNum(c, "temp3_input") + 6000));
    return m / 1000.0;
}
fn avgPowerW() f64 {
    var s: f64 = 0;
    for (cards[0..ncards]) |*c| s += hwNum(c, "power1_average");
    return s / @as(f64, @floatFromInt(@max(ncards, 1))) / 1e6;
}

// ───────────────────────── 제어 루프 ─────────────────────────
const Cfg = struct {
    t_set: f64 = 70, kp: f64 = 1.5, ki: f64 = 0.04,
    dmin: u8 = 20, dmax: u8 = 50, p0: f64 = 40, p1: f64 = 190,
    up: f64 = 2, dn: f64 = 1,
    clk_down: [2]f64 = .{ 85, 999 }, clk_up: [2]f64 = .{ 78, 990 },
    emerg: f64 = 97, emerg_off: f64 = 90, cap_w: u32 = 200, period_ms: u32 = 2000,
};
const ladder = [3][]const u8{ "0 1 2", "0 1", "0" };
var stop_flag: bool = false;

fn onSignal(_: linux.SIG) callconv(.c) void { stop_flag = true; }

fn clamp(x: f64, lo: f64, hi: f64) f64 { return @max(lo, @min(hi, x)); }

fn run(cfg: Cfg) !void {
    find();
    if (ncards == 0) return error.NoMi100;
    applyLimits(cfg.cap_w, ladder[0]);
    const dmin: f64 = @floatFromInt(cfg.dmin);
    const dmax: f64 = @floatFromInt(cfg.dmax);
    try setFan(4, cfg.dmin);
    var cur: u8 = cfg.dmin;
    var duty_f: f64 = dmin;
    var integ: f64 = 0;
    var ema = metric();
    var lv: usize = 0;
    var emerg = false;
    var tlog: i64 = 0;
    const period_s = @as(f64, @floatFromInt(cfg.period_ms)) / 1000.0;
    std.debug.print("mi100-fan: {d} card(s), cap {d}W, fan {d}-{d}%, target {d:.0}\n", .{ ncards, cfg.cap_w, cfg.dmin, cfg.dmax, cfg.t_set });
    while (!stop_flag) {
        const m = metric();
        ema += 0.5 * (m - ema);
        const p = avgPowerW();
        if (m >= cfg.emerg and !emerg) {
            emerg = true;
            try setFan(4, 100);
            cur = 100;
            duty_f = 100;
            std.debug.print("EMERGENCY fan 100 m={d:.0}\n", .{m});
        } else if (emerg and ema < cfg.emerg_off) {
            emerg = false;
            duty_f = dmax;
        }
        var ff = dmin;
        if (!emerg) {
            if (lv < 2 and ema >= cfg.clk_down[lv]) {
                lv += 1;
                setClocks(ladder[lv]);
                std.debug.print("clock -> {s} (m={d:.1})\n", .{ ladder[lv], ema });
            } else if (lv > 0 and ema < cfg.clk_up[lv - 1]) {
                lv -= 1;
                setClocks(ladder[lv]);
                std.debug.print("clock -> {s} (m={d:.1})\n", .{ ladder[lv], ema });
            }
            ff = dmin + (dmax - dmin) * clamp((p - cfg.p0) / (cfg.p1 - cfg.p0), 0, 1);
            const e = ema - cfg.t_set;
            const u_raw = ff + cfg.kp * e + integ;
            if (!((u_raw >= dmax and e > 0) or (u_raw <= dmin and e < 0)))
                integ = clamp(integ + cfg.ki * e * period_s, -20, 30);
            const u = clamp(ff + cfg.kp * e + integ, dmin, dmax);
            duty_f = if (u > duty_f) @min(u, duty_f + cfg.up) else @max(u, duty_f - cfg.dn);
            const d: u8 = @intFromFloat(@round(duty_f));
            if (d != cur) {
                try setFan(4, d);
                cur = d;
            }
        }
        const t = nowSec();
        if (t - tlog >= 30) {
            std.debug.print("m={d:.0} ema={d:.1} P={d:.0}W ff={d:.0} integ={d:.1} fan={d}% lv={d}\n", .{ m, ema, p, ff, integ, cur, lv });
            tlog = t;
        }
        sleepMs(cfg.period_ms);
    }
}

// ───────────────────────── CLI ─────────────────────────
fn usage() void {
    std.debug.print(
        \\usage: mi100-fan status
        \\       mi100-fan set <1-6> <20-100>     (FAN2는 AIO 펌프일 수 있어 --force 필요)
        \\       mi100-fan auto [1-6]             (생략하면 전체를 BMC 자동으로)
        \\       mi100-fan run [--t-set C] [--dmax %] [--dmin %] [--clk-down C] [--clk-up C] [--cap W]
        \\
    , .{});
}

fn status() !void {
    const mo = try getMode();
    const du = try getDuty();
    var n: usize = 1;
    while (n <= 6) : (n += 1) {
        if (fanRpm(n)) |r| out("FAN{d}: {s} duty={d}% {d} RPM\n", .{ n, if (mo[n - 1] == 1) "manual" else "auto  ", du[n - 1], r }) else out("FAN{d}: {s} duty={d}% (no reading)\n", .{ n, if (mo[n - 1] == 1) "manual" else "auto  ", du[n - 1] });
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    var it = init.args.iterate();
    _ = it.next();
    const sub = it.next() orelse return usage();
    const act = linux.Sigaction{ .handler = .{ .handler = onSignal }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(linux.SIG.TERM, &act, null);
    _ = linux.sigaction(linux.SIG.INT, &act, null);
    if (std.mem.eql(u8, sub, "status")) return status();
    if (std.mem.eql(u8, sub, "set")) {
        const n = std.fmt.parseInt(usize, it.next() orelse return usage(), 10) catch return usage();
        const d = std.fmt.parseInt(u8, it.next() orelse return usage(), 10) catch return usage();
        const force = if (it.next()) |f| std.mem.eql(u8, f, "--force") else false;
        if (n < 1 or n > 6 or d < 20 or d > 100) return usage();
        if (n == 2 and !force) return std.debug.print("FAN2는 AIO 펌프일 수 있어 --force 없이는 거부합니다\n", .{});
        try setFan(n, d);
        out("FAN{d} -> manual {d}%\n", .{ n, d });
        return;
    }
    if (std.mem.eql(u8, sub, "auto")) {
        const n: ?usize = if (it.next()) |s| std.fmt.parseInt(usize, s, 10) catch return usage() else null;
        try autoFan(n);
        out("auto\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "run")) {
        var cfg = Cfg{};
        while (it.next()) |a| {
            const v = it.next() orelse return usage();
            const f = std.fmt.parseFloat(f64, v) catch return usage();
            if (std.mem.eql(u8, a, "--t-set")) cfg.t_set = f
            else if (std.mem.eql(u8, a, "--dmax")) cfg.dmax = @intFromFloat(f)
            else if (std.mem.eql(u8, a, "--dmin")) cfg.dmin = @intFromFloat(f)
            else if (std.mem.eql(u8, a, "--clk-down")) cfg.clk_down[0] = f
            else if (std.mem.eql(u8, a, "--clk-up")) cfg.clk_up[0] = f
            else if (std.mem.eql(u8, a, "--cap")) cfg.cap_w = @intFromFloat(f)
            else return usage();
        }
        // 어떤 경로로 끝나도(오류, 시그널) 팬은 BMC 자동, 클럭은 사다리 0단으로 돌려놓는다.
        const res = run(cfg);
        setClocks(ladder[0]);
        autoFan(null) catch {};
        std.debug.print("exit: BMC auto\n", .{});
        return res;
    }
    usage();
}
