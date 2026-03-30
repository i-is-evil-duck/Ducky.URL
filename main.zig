const std = @import("std");
const fs = std.fs;
const time = std.time;

const PORT = 8080;
const ID_LENGTH = 6;
const DATA_DIR = "/data";
const URLS_FILE = "/data/urls.txt";

const UrlMeta = struct {
    url: []const u8,
    created: i64,
    expires: i64,
};

var gpa = std.heap.GeneralPurposeAllocator(.{}){};
const allocator = gpa.allocator();
var urls = std.StringHashMap(UrlMeta).init(allocator);
var mutex = std.Thread.Mutex{};
var urls_dirty = false;

const RATE_LIMIT = 20;
const RATE_WINDOW_SECS = 60;
var rate_limits = std.StringHashMap(struct { count: u32, window: i64 }).init(allocator);

fn parseTtl(ttl: []const u8) i64 {
    if (ttl.len < 2) return 0;
    const num = std.fmt.parseInt(i64, ttl[0 .. ttl.len - 1], 10) catch return 0;
    const unit = ttl[ttl.len - 1];
    return switch (unit) {
        'm' => num * 60,
        'h' => num * 60 * 60,
        'd' => num * 24 * 60 * 60,
        'w' => num * 7 * 24 * 60 * 60,
        'y' => num * 365 * 24 * 60 * 60,
        else => 0,
    };
}

fn isValidUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
}

fn getClientIp(conn: std.net.StreamServer.Connection) []const u8 {
    const any_ptr = @constCast(&conn.address.any);
    const ptr = @as([*]u8, @ptrCast(any_ptr));
    if (ptr[0] == 0 and ptr[1] == 2) {
        return std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ ptr[4], ptr[5], ptr[6], ptr[7] }) catch return "unknown";
    }
    return "unknown";
}

fn checkRateLimit(ip: []const u8) bool {
    const now = time.timestamp();
    const window = @divTrunc(now, RATE_WINDOW_SECS);

    mutex.lock();
    defer mutex.unlock();

    if (rate_limits.getPtr(ip)) |entry| {
        if (entry.window == window) {
            if (entry.count >= RATE_LIMIT) {
                return false;
            }
            entry.count += 1;
            return true;
        } else {
            entry.window = window;
            entry.count = 1;
            return true;
        }
    } else {
        rate_limits.put(ip, .{ .count = 1, .window = window }) catch return false;
        return true;
    }
}

fn cleanupRateLimits() void {
    const now = time.timestamp();
    const window = @divTrunc(now, RATE_WINDOW_SECS);

    mutex.lock();
    defer mutex.unlock();

    var to_delete = std.ArrayList([]const u8).init(allocator);
    defer to_delete.deinit();

    var iter = rate_limits.iterator();
    while (iter.next()) |entry| {
        if (entry.value_ptr.window < window - 1) {
            to_delete.append(entry.key_ptr.*) catch {};
        }
    }

    for (to_delete.items) |ip| {
        _ = rate_limits.remove(ip);
    }
}

pub fn main() !void {
    try fs.cwd().makePath(DATA_DIR);
    try loadUrls();

    const cleanup_thread = try std.Thread.spawn(.{}, cleanupTask, .{});
    const save_thread = try std.Thread.spawn(.{}, saveTask, .{});
    _ = cleanup_thread;
    _ = save_thread;

    var server = std.net.StreamServer.init(.{ .reuse_address = true });
    try server.listen(try std.net.Address.parseIp4("0.0.0.0", PORT));

    std.log.info("Server listening on :{d}", .{PORT});

    while (true) {
        const conn = try server.accept();
        const thread = try std.Thread.spawn(.{}, handleConnection, .{conn});
        thread.detach();
    }
}

fn loadUrls() !void {
    const file = fs.cwd().openFile(URLS_FILE, .{}) catch return;
    defer file.close();

    var buf: [8192]u8 = undefined;
    while (true) {
        const bytes = file.read(&buf) catch return;
        if (bytes == 0) break;

        var line_iter = std.mem.split(u8, buf[0..bytes], "\n");
        while (line_iter.next()) |line| {
            const trimmed = std.mem.trim(u8, line, "\r");
            if (trimmed.len == 0) continue;

            var parts = std.mem.split(u8, trimmed, "|");
            const id = parts.next() orelse continue;
            const url = parts.next() orelse continue;
            const created_str = parts.next() orelse continue;
            const expires_str = parts.next() orelse continue;

            const created = std.fmt.parseInt(i64, created_str, 10) catch continue;
            const expires = std.fmt.parseInt(i64, expires_str, 10) catch continue;

            const id_copy = try allocator.dupe(u8, id);
            const url_copy = try allocator.dupe(u8, url);
            urls.put(id_copy, .{ .url = url_copy, .created = created, .expires = expires }) catch continue;
        }
    }
}

fn saveUrls() !void {
    mutex.lock();
    defer mutex.unlock();
    if (!urls_dirty) return;
    urls_dirty = false;

    const file = try fs.cwd().createFile(URLS_FILE, .{});
    defer file.close();

    var iter = urls.iterator();
    while (iter.next()) |entry| {
        const line = try std.fmt.allocPrint(allocator, "{s}|{s}|{d}|{d}\n", .{ entry.key_ptr.*, entry.value_ptr.url, entry.value_ptr.created, entry.value_ptr.expires });
        defer allocator.free(line);
        try file.writeAll(line);
    }
}

fn handleConnection(conn: std.net.StreamServer.Connection) !void {
    defer conn.stream.close();

    var buf: [8192]u8 = undefined;
    const n = try conn.stream.read(&buf);
    if (n == 0) return;

    const request = buf[0..n];
    const end_of_header = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return;

    const req_line = request[0..end_of_header];
    var parts = std.mem.split(u8, req_line, " ");
    const method = parts.next() orelse return;
    const path = parts.next() orelse return;

    if (std.mem.eql(u8, method, "GET")) {
        if (std.mem.eql(u8, path, "/")) {
            try serveIndex(conn);
        } else if (std.mem.startsWith(u8, path, "/shorten")) {
            try serveIndex(conn);
        } else {
            const id = path[1..];
            if (id.len == ID_LENGTH and isAlphaNumeric(id)) {
                try serveRedirect(conn, id);
            } else {
                try send404(conn);
            }
        }
    } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/shorten")) {
        try handleShorten(conn, request, end_of_header + 4);
    } else {
        try send404(conn);
    }
}

fn isAlphaNumeric(s: []const u8) bool {
    for (s) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9'))) {
            return false;
        }
    }
    return true;
}

fn serveIndex(conn: std.net.StreamServer.Connection) !void {
    const html = @embedFile("index.html");
    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{html.len});
    defer allocator.free(response);
    try conn.stream.writeAll(response);
    try conn.stream.writeAll(html);
}

fn serveRedirect(conn: std.net.StreamServer.Connection, id: []const u8) !void {
    mutex.lock();
    const meta = urls.get(id);
    mutex.unlock();

    if (meta == null) {
        return serveErrorPage(conn, "Link not found", "This short link does not exist.");
    }

    const m = meta.?;
    const now = time.timestamp();

    if (m.expires > 0 and now > m.expires) {
        mutex.lock();
        _ = urls.remove(id);
        mutex.unlock();
        urls_dirty = true;
        return serveErrorPage(conn, "Link expired", "This short link has expired.");
    }

    const location = try std.fmt.allocPrint(allocator, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{m.url});
    defer allocator.free(location);
    try conn.stream.writeAll(location);
}

fn serveErrorPage(conn: std.net.StreamServer.Connection, title: []const u8, message: []const u8) !void {
    const html = try std.fmt.allocPrint(allocator, "<!DOCTYPE html><html><head><meta charset=\"UTF-8\"><title>{s}</title><style>{{.body{{font-family:system-ui,sans-serif;max-width:500px;margin:100px auto;padding:20px;background:#0f0f0f;color:#fff;text-align:center}}h1{{color:#f55}}p{{color:#888;margin:20px 0}}a{{color:#69f}}</style></head><body><h1>{s}</h1><p>{s}</p><a href=\"/\">Create new link</a></body></html>", .{ title, title, message });
    defer allocator.free(html);

    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ html.len, html });
    defer allocator.free(response);
    try conn.stream.writeAll(response);
}

fn parseJsonField(body: []const u8, field: []const u8) ?[]const u8 {
    const search = std.fmt.allocPrint(allocator, "\"{s}\":", .{field}) catch return null;
    defer allocator.free(search);

    const idx = std.mem.indexOf(u8, body, search) orelse return null;
    const start = idx + search.len;
    if (start >= body.len) return null;

    if (body[start] != '"') return null;
    const value_start = start + 1;
    const end = std.mem.indexOf(u8, body[value_start..], "\"") orelse return null;
    return body[value_start..(value_start + end)];
}

fn handleShorten(conn: std.net.StreamServer.Connection, request: []const u8, body_start: usize) !void {
    const ip = getClientIp(conn);
    const is_unknown = std.mem.eql(u8, ip, "unknown");
    if (!checkRateLimit(ip)) {
        if (!is_unknown) allocator.free(ip);
        return send429(conn, "Rate limit exceeded. Max 20 links per minute.");
    }
    if (!is_unknown) allocator.free(ip);

    const body = request[body_start..];

    const url = parseJsonField(body, "url") orelse {
        return sendError(conn, "Missing 'url' field");
    };

    if (!isValidUrl(url)) {
        return sendError(conn, "URL must start with http:// or https://");
    }

    const ttl_str = parseJsonField(body, "ttl");
    var ttl_seconds: i64 = 0;
    if (ttl_str) |t| {
        ttl_seconds = parseTtl(t);
    }

    const id = try generateId();
    const now = time.timestamp();
    const expires = if (ttl_seconds > 0) now + ttl_seconds else 0;

    const id_copy = try allocator.dupe(u8, id);
    const url_copy = try allocator.dupe(u8, url);

    mutex.lock();
    try urls.put(id_copy, .{ .url = url_copy, .created = now, .expires = expires });
    mutex.unlock();
    urls_dirty = true;

    const resp = try std.fmt.allocPrint(allocator, "{{\"id\":\"{s}\",\"url\":\"/{s}\"}}", .{ id, id });
    defer allocator.free(resp);

    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ resp.len, resp });
    defer allocator.free(response);
    try conn.stream.writeAll(response);
}

fn sendError(conn: std.net.StreamServer.Connection, msg: []const u8) !void {
    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ msg.len, msg });
    defer allocator.free(response);
    try conn.stream.writeAll(response);
}

fn send429(conn: std.net.StreamServer.Connection, msg: []const u8) !void {
    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 429 Too Many Requests\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\nRetry-After: 60\r\n\r\n{s}", .{ msg.len, msg });
    defer allocator.free(response);
    try conn.stream.writeAll(response);
}

fn send404(conn: std.net.StreamServer.Connection) !void {
    const body = "Not Found";
    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer allocator.free(response);
    try conn.stream.writeAll(response);
}

fn generateId() ![]const u8 {
    const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var id: [ID_LENGTH]u8 = undefined;
    var rand = std.rand.DefaultPrng.init(@intCast(time.milliTimestamp()));
    for (&id) |*c| {
        c.* = chars[rand.random().int(u8) % chars.len];
    }
    return try allocator.dupe(u8, &id);
}

fn cleanupTask() !void {
    while (true) {
        time.sleep(60 * time.ns_per_s);
        cleanupRateLimits();
        const now = time.timestamp();

        mutex.lock();
        var to_delete = std.ArrayList([]const u8).init(allocator);
        defer to_delete.deinit();

        var iter = urls.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.expires > 0 and entry.value_ptr.expires < now) {
                try to_delete.append(try allocator.dupe(u8, entry.key_ptr.*));
            }
        }

        for (to_delete.items) |id| {
            if (urls.remove(id)) {
                if (urls.getEntry(id)) |entry| {
                    allocator.free(entry.value_ptr.url);
                    _ = urls.remove(id);
                }
                urls_dirty = true;
            }
            allocator.free(id);
        }
        mutex.unlock();
    }
}

fn saveTask() !void {
    while (true) {
        time.sleep(10 * time.ns_per_s);
        if (urls_dirty) {
            saveUrls() catch {};
        }
    }
}
