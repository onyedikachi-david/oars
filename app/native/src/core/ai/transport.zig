//! Native HTTP transport for authenticated provider SSE POSTs and bounded
//! JSON REST POSTs (used by Exa `/search` and `/contents`).

const std = @import("std");
const types = @import("types.zig");
const provider = @import("provider.zig");
const credentials = @import("credentials.zig");
const sse = @import("sse.zig");

pub const connect_timeout_ns: i128 = 10 * std.time.ns_per_s;
pub const first_byte_timeout_ns: i128 = 30 * std.time.ns_per_s;
pub const idle_timeout_ns: i128 = 30 * std.time.ns_per_s;
pub const total_timeout_ns: i128 = 120 * std.time.ns_per_s;
pub const default_user_agent = "Oars/1.0 (+https://oars.dev)";

pub const Error = error{
    InvalidUrl,
    InvalidRequestId,
    RequestTooLarge,
    ConnectFailed,
    WriteFailed,
    HeadersInvalid,
    HeadersTooLarge,
    RedirectRejected,
    AuthenticationFailed,
    RateLimited,
    ServerFailed,
    ProtocolFailed,
    BodyFailed,
    BodyTooLarge,
    Timeout,
    Canceled,
    OutOfMemory,
};

pub const Cancellation = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn cancel(self: *Cancellation) void {
        self.requested.store(true, .release);
    }

    pub fn isCanceled(self: *const Cancellation) bool {
        return self.requested.load(.acquire);
    }
};

pub const Timeouts = struct {
    connect_ms: i64 = @intCast(connect_timeout_ns / std.time.ns_per_ms),
    first_byte_ms: i64 = @intCast(first_byte_timeout_ns / std.time.ns_per_ms),
    idle_ms: i64 = @intCast(idle_timeout_ns / std.time.ns_per_ms),
    total_ms: i64 = @intCast(total_timeout_ns / std.time.ns_per_ms),
    poll_ms: i64 = 25,
};

pub const Phase = enum(u8) { connecting, waiting_first_byte, streaming, done };

pub const Observer = struct {
    context: ?*anyopaque = null,
    response_fn: *const fn (?*anyopaque, []const u8) void = ignoreResponse,
    progress_fn: *const fn (?*anyopaque, Phase, usize) void = ignoreProgress,

    fn ignoreResponse(_: ?*anyopaque, _: []const u8) void {}
    fn ignoreProgress(_: ?*anyopaque, _: Phase, _: usize) void {}
};

pub const Progress = struct {
    phase: std.atomic.Value(u8) = .init(@intFromEnum(Phase.connecting)),
    started_ms: std.atomic.Value(i64) = .init(0),
    phase_started_ms: std.atomic.Value(i64) = .init(0),
    last_byte_ms: std.atomic.Value(i64) = .init(0),
    received_bytes: std.atomic.Value(usize) = .init(0),
    provider_request_id: [256]u8 = undefined,
    provider_request_id_len: std.atomic.Value(usize) = .init(0),

    fn start(self: *Progress, now_ms: i64) void {
        self.started_ms.store(now_ms, .release);
        self.received_bytes.store(0, .release);
        self.provider_request_id_len.store(0, .release);
        self.set(.connecting, now_ms);
    }

    fn set(self: *Progress, phase: Phase, now_ms: i64) void {
        self.phase_started_ms.store(now_ms, .release);
        self.last_byte_ms.store(now_ms, .release);
        self.phase.store(@intFromEnum(phase), .release);
    }

    fn touch(self: *Progress, now_ms: i64) void {
        self.last_byte_ms.store(now_ms, .release);
    }

    fn current(self: *const Progress) Phase {
        return @enumFromInt(self.phase.load(.acquire));
    }

    fn setRequestId(self: *Progress, request_id: []const u8) void {
        if (request_id.len > 0) @memcpy(self.provider_request_id[0..request_id.len], request_id);
        self.provider_request_id_len.store(request_id.len, .release);
    }

    fn requestId(self: *const Progress) []const u8 {
        return self.provider_request_id[0..self.provider_request_id_len.load(.acquire)];
    }
};

pub const Meta = struct {
    status: u16,
    provider_request_id: [256]u8 = undefined,
    provider_request_id_len: usize = 0,

    pub fn requestId(self: *const Meta) []const u8 {
        return self.provider_request_id[0..self.provider_request_id_len];
    }
};

/// Bounded response returned by `postJson` / `postJsonTimed`.
/// Carries the raw HTTP status and body (including non-2xx JSON or Cloudflare
/// HTML error bodies) plus security-relevant response headers such as
/// `x-exa-processing-region` and `x-request-id`.
pub const JsonResponse = struct {
    status: u16,
    body: []u8,
    content_type: [128]u8 = undefined,
    content_type_len: usize = 0,
    provider_request_id: [256]u8 = undefined,
    provider_request_id_len: usize = 0,
    exa_processing_region: [64]u8 = undefined,
    exa_processing_region_len: usize = 0,
    retry_after_seconds: ?u64 = null,

    pub fn contentType(self: *const JsonResponse) []const u8 {
        return self.content_type[0..self.content_type_len];
    }

    pub fn requestId(self: *const JsonResponse) []const u8 {
        return self.provider_request_id[0..self.provider_request_id_len];
    }

    pub fn exaProcessingRegion(self: *const JsonResponse) []const u8 {
        return self.exa_processing_region[0..self.exa_processing_region_len];
    }

    pub fn deinit(self: *JsonResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

pub fn composeEndpoint(output: []u8, base_url: []const u8, suffix: []const u8) Error![]const u8 {
    const normalized = provider.normalizeBaseUrl(base_url) catch return error.InvalidUrl;
    if (suffix.len < 2 or suffix[0] != '/' or std.mem.indexOfAny(u8, suffix, "?#\\") != null) return error.InvalidUrl;
    return std.fmt.bufPrint(output, "{s}{s}", .{ normalized, suffix }) catch error.InvalidUrl;
}

fn validRequestId(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', ':', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn validHeaderToken(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

fn copyProviderRequestId(head: std.http.Client.Response.Head, meta: *Meta) Error!void {
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "x-request-id")) continue;
        if (meta.provider_request_id_len != 0 or header.value.len == 0 or header.value.len > meta.provider_request_id.len) return error.HeadersInvalid;
        if (!validHeaderToken(header.value)) return error.HeadersInvalid;
        @memcpy(meta.provider_request_id[0..header.value.len], header.value);
        meta.provider_request_id_len = header.value.len;
    }
}

fn copyJsonHeaders(head: std.http.Client.Response.Head, resp: *JsonResponse) void {
    if (head.content_type) |ct| {
        const len = @min(ct.len, resp.content_type.len);
        @memcpy(resp.content_type[0..len], ct[0..len]);
        resp.content_type_len = len;
    }
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-request-id")) {
            if (resp.provider_request_id_len == 0 and validHeaderToken(header.value) and header.value.len <= resp.provider_request_id.len) {
                @memcpy(resp.provider_request_id[0..header.value.len], header.value);
                resp.provider_request_id_len = header.value.len;
            }
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-exa-processing-region")) {
            const trimmed = std.mem.trim(u8, header.value, " \t");
            if (validHeaderToken(trimmed) and trimmed.len <= resp.exa_processing_region.len) {
                @memcpy(resp.exa_processing_region[0..trimmed.len], trimmed);
                resp.exa_processing_region_len = trimmed.len;
            }
        } else if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
            const trimmed = std.mem.trim(u8, header.value, " \t");
            resp.retry_after_seconds = std.fmt.parseInt(u64, trimmed, 10) catch null;
        }
    }
}

/// Executes exactly one authenticated SSE POST. Never follows a redirect and
/// never retries.
pub fn postSse(
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    client_request_id: []const u8,
    body: []const u8,
    progress: ?*Progress,
    cancellation: *const Cancellation,
    sink: sse.Sink,
) anyerror!Meta {
    if (!validRequestId(client_request_id)) return error.InvalidRequestId;
    if (body.len == 0 or body.len > types.max_request_body_bytes) return error.RequestTooLarge;
    if (secret.len == 0 or secret.len > credentials.max_secret_bytes) return error.AuthenticationFailed;
    const uri = std.Uri.parse(endpoint) catch return error.InvalidUrl;
    if (progress) |value| value.start(nowMs(io));

    var authorization: ["Bearer ".len + credentials.max_secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &authorization);
    @memcpy(authorization[0.."Bearer ".len], "Bearer ");
    @memcpy(authorization["Bearer ".len .. "Bearer ".len + secret.len], secret.slice());
    const authorization_value = authorization[0 .. "Bearer ".len + secret.len];
    const extra_headers = [_]std.http.Header{
        .{ .name = "accept", .value = "text/event-stream" },
        .{ .name = "user-agent", .value = default_user_agent },
        .{ .name = "x-client-request-id", .value = client_request_id },
    };

    if (cancellation.isCanceled()) return error.Canceled;
    var client: std.http.Client = .{ .allocator = allocator, .io = io, .read_buffer_size = types.max_response_headers_bytes };
    defer client.deinit();
    var request = client.request(.POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = .{ .override = authorization_value },
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &extra_headers,
    }) catch return error.ConnectFailed;
    defer request.deinit();
    if (cancellation.isCanceled()) return error.Canceled;
    request.sendBodyComplete(@constCast(body)) catch return error.WriteFailed;
    if (progress) |value| value.set(.waiting_first_byte, nowMs(io));
    if (cancellation.isCanceled()) return error.Canceled;
    var response = request.receiveHead(&.{}) catch |err| return switch (err) {
        error.HttpHeadersOversize => error.HeadersTooLarge,
        error.TooManyHttpRedirects => error.RedirectRejected,
        else => error.HeadersInvalid,
    };
    var meta = Meta{ .status = @intFromEnum(response.head.status) };
    try copyProviderRequestId(response.head, &meta);
    if (progress) |value| {
        value.setRequestId(meta.requestId());
        value.set(.streaming, nowMs(io));
    }
    const status = meta.status;
    if (status >= 300 and status < 400) return error.RedirectRejected;
    if (status == 401 or status == 403) return error.AuthenticationFailed;
    if (status == 429) return error.RateLimited;
    if (status >= 500) return error.ServerFailed;
    if (status < 200 or status >= 300) return error.ProtocolFailed;
    const content_type = response.head.content_type orelse return error.ProtocolFailed;
    if (!std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) return error.ProtocolFailed;

    var transfer_buffer: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var parser = sse.Parser.init(allocator);
    defer parser.deinit();
    while (true) {
        if (cancellation.isCanceled()) return error.Canceled;
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.BodyFailed,
        };
        if (progress) |value| {
            _ = value.received_bytes.fetchAdd(1, .acq_rel);
            value.touch(nowMs(io));
        }
        try parser.feed(&.{byte}, sink);
    }
    try parser.finish();
    if (progress) |value| value.set(.done, nowMs(io));
    return meta;
}

/// Executes one bounded, non-streaming JSON POST with `.redirect_behavior = .unhandled`,
/// explicit `Authorization: Bearer` (wiped via `std.crypto.secureZero`), and
/// explicit `User-Agent`. Returns raw status + bounded body for non-3xx responses
/// so callers (e.g. Exa) can inspect JSON error tags or Cloudflare WAF HTML 403s.
pub fn postJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    body: []const u8,
    max_response_bytes: usize,
    progress: ?*Progress,
    cancellation: *const Cancellation,
) Error!JsonResponse {
    if (body.len == 0 or body.len > types.max_request_body_bytes) return error.RequestTooLarge;
    if (secret.len == 0 or secret.len > credentials.max_secret_bytes) return error.AuthenticationFailed;
    const uri = std.Uri.parse(endpoint) catch return error.InvalidUrl;
    if (progress) |value| value.start(nowMs(io));

    var authorization: ["Bearer ".len + credentials.max_secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &authorization);
    @memcpy(authorization[0.."Bearer ".len], "Bearer ");
    @memcpy(authorization["Bearer ".len .. "Bearer ".len + secret.len], secret.slice());
    const authorization_value = authorization[0 .. "Bearer ".len + secret.len];
    const extra_headers = [_]std.http.Header{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "user-agent", .value = default_user_agent },
    };

    if (cancellation.isCanceled()) return error.Canceled;
    var client: std.http.Client = .{ .allocator = allocator, .io = io, .read_buffer_size = types.max_response_headers_bytes };
    defer client.deinit();
    var request = client.request(.POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = .{ .override = authorization_value },
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &extra_headers,
    }) catch return error.ConnectFailed;
    defer request.deinit();
    if (cancellation.isCanceled()) return error.Canceled;
    request.sendBodyComplete(@constCast(body)) catch return error.WriteFailed;
    if (progress) |value| value.set(.waiting_first_byte, nowMs(io));
    if (cancellation.isCanceled()) return error.Canceled;
    var response = request.receiveHead(&.{}) catch |err| return switch (err) {
        error.HttpHeadersOversize => error.HeadersTooLarge,
        error.TooManyHttpRedirects => error.RedirectRejected,
        else => error.HeadersInvalid,
    };
    const status: u16 = @intFromEnum(response.head.status);
    if (status >= 300 and status < 400) return error.RedirectRejected;

    var result = JsonResponse{
        .status = status,
        .body = &.{},
    };
    copyJsonHeaders(response.head, &result);
    if (progress) |value| {
        value.setRequestId(result.requestId());
        value.set(.streaming, nowMs(io));
    }

    var transfer_buffer: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (true) {
        if (cancellation.isCanceled()) return error.Canceled;
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.BodyFailed,
        };
        if (out.items.len >= max_response_bytes) return error.BodyTooLarge;
        out.append(allocator, byte) catch return error.OutOfMemory;
        if (progress) |value| {
            _ = value.received_bytes.fetchAdd(1, .acq_rel);
            value.touch(nowMs(io));
        }
    }
    result.body = out.toOwnedSlice(allocator) catch return error.OutOfMemory;
    if (progress) |value| value.set(.done, nowMs(io));
    return result;
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const PostTaskResult = union(enum) { ok: Meta, failed: anyerror };

const PostTaskArgs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    client_request_id: []const u8,
    body: []const u8,
    progress: *Progress,
    cancellation: *const Cancellation,
    sink: sse.Sink,
};

fn postTask(args: PostTaskArgs) PostTaskResult {
    const meta = postSse(args.allocator, args.io, args.endpoint, args.secret, args.client_request_id, args.body, args.progress, args.cancellation, args.sink) catch |err| return .{ .failed = err };
    return .{ .ok = meta };
}

const PostJsonTaskResult = union(enum) { ok: JsonResponse, failed: Error };

const PostJsonTaskArgs = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    body: []const u8,
    max_response_bytes: usize,
    progress: *Progress,
    cancellation: *const Cancellation,
};

fn postJsonTask(args: PostJsonTaskArgs) PostJsonTaskResult {
    const resp = postJson(args.allocator, args.io, args.endpoint, args.secret, args.body, args.max_response_bytes, args.progress, args.cancellation) catch |err| return .{ .failed = err };
    return .{ .ok = resp };
}

fn timeoutTick(io: std.Io, milliseconds: i64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(@max(milliseconds, 1))), .awake) catch {};
}

pub fn postSseTimed(
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    client_request_id: []const u8,
    body: []const u8,
    cancellation: *Cancellation,
    sink: sse.Sink,
    timeouts: Timeouts,
) anyerror!Meta {
    return postSseTimedObserved(allocator, io, endpoint, secret, client_request_id, body, cancellation, sink, timeouts, .{});
}

pub fn postSseTimedObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    client_request_id: []const u8,
    body: []const u8,
    cancellation: *Cancellation,
    sink: sse.Sink,
    timeouts: Timeouts,
    observer: Observer,
) anyerror!Meta {
    var progress = Progress{};
    const started_at = nowMs(io);
    progress.start(started_at);
    var last_progress_at = started_at;
    var response_reported = false;
    const Selected = union(enum) { request: PostTaskResult, tick: void };
    var selected_buffer: [2]Selected = undefined;
    var select = std.Io.Select(Selected).init(io, &selected_buffer);
    defer select.cancelDiscard();
    try select.concurrent(.request, postTask, .{PostTaskArgs{
        .allocator = allocator,
        .io = io,
        .endpoint = endpoint,
        .secret = secret,
        .client_request_id = client_request_id,
        .body = body,
        .progress = &progress,
        .cancellation = cancellation,
        .sink = sink,
    }});
    select.async(.tick, timeoutTick, .{ io, timeouts.poll_ms });
    while (true) switch (try select.await()) {
        .request => |result| return switch (result) {
            .ok => |meta| blk: {
                if (!response_reported) observer.response_fn(observer.context, meta.requestId());
                observer.progress_fn(observer.context, .done, progress.received_bytes.load(.acquire));
                break :blk meta;
            },
            .failed => |err| {
                const phase = progress.current();
                if (!response_reported and (phase == .streaming or phase == .done)) {
                    observer.response_fn(observer.context, progress.requestId());
                }
                return err;
            },
        },
        .tick => {
            const now = nowMs(io);
            const phase = progress.current();
            if (phase == .streaming and !response_reported) {
                observer.response_fn(observer.context, progress.requestId());
                response_reported = true;
            }
            if (phase != .done and now - last_progress_at >= 100) {
                observer.progress_fn(observer.context, phase, progress.received_bytes.load(.acquire));
                last_progress_at = now;
            }
            const total_elapsed = now - progress.started_ms.load(.acquire);
            const phase_elapsed = now - progress.phase_started_ms.load(.acquire);
            const idle_elapsed = now - progress.last_byte_ms.load(.acquire);
            if (cancellation.isCanceled()) return error.Canceled;
            const timed_out = total_elapsed >= timeouts.total_ms or switch (phase) {
                .connecting => phase_elapsed >= timeouts.connect_ms,
                .waiting_first_byte => phase_elapsed >= timeouts.first_byte_ms,
                .streaming => idle_elapsed >= timeouts.idle_ms,
                .done => false,
            };
            if (timed_out) {
                cancellation.cancel();
                return error.Timeout;
            }
            select.async(.tick, timeoutTick, .{ io, timeouts.poll_ms });
        },
    };
}

/// Runs one non-streaming JSON POST under cancellable timed I/O.
pub fn postJsonTimed(
    allocator: std.mem.Allocator,
    io: std.Io,
    endpoint: []const u8,
    secret: *const credentials.SecretBuffer,
    body: []const u8,
    max_response_bytes: usize,
    cancellation: *Cancellation,
    timeouts: Timeouts,
) Error!JsonResponse {
    var progress = Progress{};
    progress.start(nowMs(io));
    const Selected = union(enum) { request: PostJsonTaskResult, tick: void };
    var selected_buffer: [2]Selected = undefined;
    var select = std.Io.Select(Selected).init(io, &selected_buffer);
    defer select.cancelDiscard();
    select.concurrent(.request, postJsonTask, .{PostJsonTaskArgs{
        .allocator = allocator,
        .io = io,
        .endpoint = endpoint,
        .secret = secret,
        .body = body,
        .max_response_bytes = max_response_bytes,
        .progress = &progress,
        .cancellation = cancellation,
    }}) catch return error.OutOfMemory;
    select.async(.tick, timeoutTick, .{ io, timeouts.poll_ms });
    while (true) {
        const next = select.await() catch return error.Canceled;
        switch (next) {
            .request => |result| return switch (result) {
                .ok => |resp| resp,
                .failed => |err| err,
            },
            .tick => {
                const now = nowMs(io);
                const phase = progress.current();
                const total_elapsed = now - progress.started_ms.load(.acquire);
                const phase_elapsed = now - progress.phase_started_ms.load(.acquire);
                const idle_elapsed = now - progress.last_byte_ms.load(.acquire);
                if (cancellation.isCanceled()) return error.Canceled;
                const timed_out = total_elapsed >= timeouts.total_ms or switch (phase) {
                    .connecting => phase_elapsed >= timeouts.connect_ms,
                    .waiting_first_byte => phase_elapsed >= timeouts.first_byte_ms,
                    .streaming => idle_elapsed >= timeouts.idle_ms,
                    .done => false,
                };
                if (timed_out) {
                    cancellation.cancel();
                    return error.Timeout;
                }
                select.async(.tick, timeoutTick, .{ io, timeouts.poll_ms });
            },
        }
    }
}

test "transport composes only reviewed fixed endpoints" {
    var buffer: [600]u8 = undefined;
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", try composeEndpoint(&buffer, "https://api.openai.com/v1/", "/responses"));
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", try composeEndpoint(&buffer, "http://localhost:11434/v1", "/chat/completions"));
    try std.testing.expectEqualStrings("https://api.exa.ai/search", try composeEndpoint(&buffer, "https://api.exa.ai", "/search"));
    try std.testing.expectError(error.InvalidUrl, composeEndpoint(&buffer, "https://api.openai.com/v1", "https://evil.example"));
    try std.testing.expectError(error.InvalidUrl, composeEndpoint(&buffer, "https://api.openai.com/v1", "/responses?redirect=1"));
}

test "postJsonTimed captures EU region header, non-JSON 403 body, and rejects redirects" {
    const io = std.testing.io;
    const Mode = enum { json_eu, waf_html_403, redirect };
    const Server = struct {
        io: std.Io,
        server: *std.Io.net.Server,
        mode: Mode,
        saw_auth: std.atomic.Value(bool) = .init(false),
        saw_ua: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.runFallible() catch {};
        }

        fn runFallible(self: *@This()) !void {
            var stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            var send_buf: [4096]u8 = undefined;
            var recv_buf: [4096]u8 = undefined;
            var r = stream.reader(self.io, &recv_buf);
            var w = stream.writer(self.io, &send_buf);
            var http_server = std.http.Server.init(&r.interface, &w.interface);
            var req = try http_server.receiveHead();
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.eql(u8, h.value, "Bearer exa-fixture-key")) self.saw_auth.store(true, .release);
                if (std.ascii.eqlIgnoreCase(h.name, "user-agent") and std.mem.indexOf(u8, h.value, "Oars") != null) self.saw_ua.store(true, .release);
            }
            switch (self.mode) {
                .json_eu => try req.respond("{\"requestId\":\"req-eu-1\",\"results\":[]}", .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        .{ .name = "x-exa-processing-region", .value = "eu" },
                        .{ .name = "x-request-id", .value = "req-eu-1" },
                    },
                }),
                .waf_html_403 => try req.respond("<html><title>Attention Required! | Cloudflare</title></html>", .{
                    .status = .forbidden,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/html" }},
                }),
                .redirect => try req.respond("redirect", .{
                    .status = .temporary_redirect,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "location", .value = "https://evil.example/steal" }},
                }),
            }
        }
    };

    var secret = try credentials.SecretBuffer.fromSlice("exa-fixture-key");
    defer secret.clear();

    // 1. JSON 200 with EU header
    {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        var srv = Server{ .io = io, .server = &listener, .mode = .json_eu };
        const t = try std.Thread.spawn(.{}, Server.run, .{&srv});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/search", .{listener.socket.address.getPort()});
        var cancel = Cancellation{};
        var resp = try postJsonTimed(std.testing.allocator, io, url, &secret, "{\"query\":\"linux\"}", types.max_exa_response_bytes, &cancel, .{});
        defer resp.deinit(std.testing.allocator);
        t.join();
        try std.testing.expect(srv.saw_auth.load(.acquire));
        try std.testing.expect(srv.saw_ua.load(.acquire));
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("eu", resp.exaProcessingRegion());
        try std.testing.expectEqualStrings("req-eu-1", resp.requestId());
    }

    // 2. Non-JSON Cloudflare HTML 403
    {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        var srv = Server{ .io = io, .server = &listener, .mode = .waf_html_403 };
        const t = try std.Thread.spawn(.{}, Server.run, .{&srv});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/search", .{listener.socket.address.getPort()});
        var cancel = Cancellation{};
        var resp = try postJsonTimed(std.testing.allocator, io, url, &secret, "{\"query\":\"linux\"}", types.max_exa_response_bytes, &cancel, .{});
        defer resp.deinit(std.testing.allocator);
        t.join();
        try std.testing.expectEqual(@as(u16, 403), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "Cloudflare") != null);
    }

    // 3. Redirect rejected
    {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        var srv = Server{ .io = io, .server = &listener, .mode = .redirect };
        const t = try std.Thread.spawn(.{}, Server.run, .{&srv});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/search", .{listener.socket.address.getPort()});
        var cancel = Cancellation{};
        const res = postJsonTimed(std.testing.allocator, io, url, &secret, "{\"query\":\"linux\"}", types.max_exa_response_bytes, &cancel, .{});
        t.join();
        try std.testing.expectError(error.RedirectRejected, res);
    }
}
