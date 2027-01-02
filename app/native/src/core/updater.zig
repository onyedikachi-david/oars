//! Automatic updates for the packaged desktop app.
//!
//! One worker thread fetches a signed release feed, picks the package that
//! matches how this copy was installed, and downloads it. Nothing on disk
//! changes while Oars runs: `applyPending` starts a small helper that waits for
//! the process to exit, installs the package, and optionally starts Oars again.
//!
//! Trust comes from the Ed25519 signature over the feed payload, which carries
//! the size and SHA-256 of every package. Download URLs are built here from the
//! version and a fixed base, never read from the feed.

const std = @import("std");
const builtin = @import("builtin");
const updates = @import("updates.zig");

const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

const max_feed_bytes = 64 * 1024;
const max_package_bytes = 512 * 1024 * 1024;
/// A transfer that receives nothing for this long is abandoned.
const stall_timeout_ms = 60 * 1000;
const watch_interval_ms = 100;

const posix_helper = @embedFile("update_install/install.sh");
const windows_helper = @embedFile("update_install/install.ps1");

pub const Config = struct {
    feed_url: []const u8 = "https://raw.githubusercontent.com/onyedikachi-david/oars/updates/native.json",
    download_base: []const u8 = "https://github.com/onyedikachi-david/oars/releases/download",
    /// The same key as updates/public-key.ed25519.
    public_key: []const u8 = "jBWQdcS9UifroKZfHCu1tj1Nt0qssL7FHI2TJa5YI58=",
    current_version: []const u8 = updates.version,
};

/// How this copy of Oars was installed, which decides how it can be replaced.
pub const Kind = enum {
    /// Not a packaged build.
    development,
    /// Owned by a package manager, which has to do the update.
    managed,
    /// Packaged, but in a place or form Oars cannot replace.
    portable,
    msi,
    nsis,
    mac_app,
    linux_dir,

    pub fn canInstall(self: Kind) bool {
        return switch (self) {
            .msi, .nsis, .mac_app, .linux_dir => true,
            .development, .managed, .portable => false,
        };
    }
};

pub const Phase = enum { idle, checking, current, available, downloading, ready, failed };

pub const Failure = enum { none, network, invalid_feed, no_package, bad_package, storage, install };

pub const Status = struct {
    phase: Phase = .idle,
    kind: Kind = .development,
    failure: Failure = .none,
    received: u64 = 0,
    total: u64 = 0,
    version_buf: [32]u8 = undefined,
    version_len: usize = 0,
    notes_buf: [3584]u8 = undefined,
    notes_len: usize = 0,

    pub fn version(self: *const Status) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn notes(self: *const Status) []const u8 {
        return self.notes_buf[0..self.notes_len];
    }

    pub fn busy(self: *const Status) bool {
        return self.phase == .checking or self.phase == .downloading;
    }
};

pub const Asset = struct { name: []const u8, size: u64, sha256: []const u8 };

pub const Payload = struct {
    schema_version: u8,
    version: []const u8,
    notes: []const u8,
    assets: []const Asset,
};

/// Verifies the signature before looking at anything inside the payload. The
/// result points into `arena`.
pub fn parseSignedFeed(arena: Allocator, data: []const u8, public_key: []const u8) !Payload {
    if (data.len > max_feed_bytes) return error.FeedTooLarge;
    const Envelope = struct { payload: []const u8, signature: []const u8 };
    const envelope = try std.json.parseFromSliceLeaky(Envelope, arena, data, .{});
    var key_bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    try decodeExact(&key_bytes, public_key);
    var signature_bytes: [Ed25519.Signature.encoded_length]u8 = undefined;
    try decodeExact(&signature_bytes, envelope.signature);
    const key = try Ed25519.PublicKey.fromBytes(key_bytes);
    try Ed25519.Signature.fromBytes(signature_bytes).verify(envelope.payload, key);

    const payload = try std.json.parseFromSliceLeaky(Payload, arena, envelope.payload, .{ .ignore_unknown_fields = true });
    if (payload.schema_version != 1) return error.InvalidFeed;
    _ = try updates.parseVersion(payload.version);
    return payload;
}

fn decodeExact(out: []u8, text: []const u8) !void {
    const decoder = std.base64.standard.Decoder;
    if (try decoder.calcSizeForSlice(text) != out.len) return error.InvalidLength;
    try decoder.decode(out, text);
}

pub fn packageName(buf: []u8, kind: Kind, version: []const u8) ![]const u8 {
    const arch = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "arm64",
        else => return error.NoPackage,
    };
    return switch (kind) {
        .msi => std.fmt.bufPrint(buf, "oars-native-v{s}-windows-{s}.msi", .{ version, arch }),
        .nsis => std.fmt.bufPrint(buf, "oars-native-v{s}-windows-{s}-setup.exe", .{ version, arch }),
        .mac_app => std.fmt.bufPrint(buf, "oars-native-v{s}-macos-{s}.zip", .{ version, arch }),
        .linux_dir => std.fmt.bufPrint(buf, "oars-native-v{s}-linux-{s}.tar.gz", .{ version, arch }),
        .development, .managed, .portable => error.NoPackage,
    };
}

const Location = struct { kind: Kind, target: []const u8 };

fn detect(io: std.Io, arena: Allocator, exe: []const u8, environ: *const std.process.Environ.Map) Location {
    return detectFallible(io, arena, exe, environ) catch .{ .kind = .development, .target = "" };
}

fn detectFallible(io: std.Io, arena: Allocator, exe: []const u8, environ: *const std.process.Environ.Map) !Location {
    const path = std.fs.path;
    const bin = path.dirname(exe) orelse return error.NoParent;
    const root = path.dirname(bin) orelse return error.NoParent;
    switch (builtin.os.tag) {
        .macos => {
            if (!std.mem.endsWith(u8, root, ".app/Contents")) return .{ .kind = .development, .target = "" };
            const bundle = path.dirname(root).?;
            const parent = path.dirname(bundle) orelse return error.NoParent;
            // Quarantined apps and disk images run from read-only mounts.
            const movable = !contains(bundle, "/AppTranslocation/") and !std.mem.startsWith(u8, bundle, "/Volumes/");
            if (!movable or !writable(io, parent)) return .{ .kind = .portable, .target = bundle };
            return .{ .kind = .mac_app, .target = bundle };
        },
        .linux => {
            if (!exists(io, try path.join(arena, &.{ root, "package-manifest.zon" }))) return .{ .kind = .development, .target = "" };
            if (contains(root, "/Caskroom/") or contains(root, "/Cellar/") or std.mem.startsWith(u8, root, "/nix/")) return .{ .kind = .managed, .target = root };
            return .{ .kind = if (writable(io, root)) .linux_dir else .portable, .target = root };
        },
        .windows => {
            if (!exists(io, try path.join(arena, &.{ root, "package-manifest.zon" }))) return .{ .kind = .development, .target = "" };
            if (std.ascii.findIgnoreCase(root, "\\scoop\\") != null) return .{ .kind = .managed, .target = root };
            if (exists(io, try path.join(arena, &.{ root, "Uninstall.exe" }))) return .{ .kind = .nsis, .target = root };
            if (environ.get("LOCALAPPDATA")) |local| {
                const msi_root = try path.join(arena, &.{ local, "Oars" });
                // A portable copy can sit in the same folder without being installed.
                if (std.ascii.eqlIgnoreCase(root, msi_root) and msiRegistered()) return .{ .kind = .msi, .target = root };
            }
            return .{ .kind = .portable, .target = root };
        },
        else => return .{ .kind = .development, .target = "" },
    }
}

/// The MSI writes this value for its executable and removes it on uninstall.
fn msiRegistered() bool {
    const key = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Oars\\Install");
    const value = std.unicode.utf8ToUtf16LeStringLiteral("MainExecutable");
    const current_user: usize = @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x80000001)))));
    const accept_dword = 0x10;
    return RegGetValueW(current_user, key, value, accept_dword, null, null, null) == 0;
}

extern "advapi32" fn RegGetValueW(
    key: usize,
    subkey: [*:0]const u16,
    value: [*:0]const u16,
    flags: u32,
    kind: ?*u32,
    data: ?*anyopaque,
    size: ?*u32,
) callconv(.winapi) i32;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn writable(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{ .write = true }) catch return false;
    return true;
}

/// Lives for the whole process. A worker that is still running at exit is ended
/// by the exit, which at worst leaves a `.part` file for the next download to
/// overwrite.
pub const Updater = struct {
    config: Config = .{},
    threaded: std.Io.Threaded = undefined,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    environ: std.process.Environ.Map = undefined,
    dir: []const u8 = "",
    exe: []const u8 = "",
    target: []const u8 = "",
    initialized: bool = false,

    mutex: std.atomic.Mutex = .unlocked,
    status: Status = .{},
    /// The verified package waiting to be installed.
    package: []const u8 = "",
    package_sha256: [Sha256.digest_length]u8 = undefined,
    package_size: u64 = 0,

    progress: std.atomic.Value(u64) = .init(0),
    applied: std.atomic.Value(bool) = .init(false),

    /// `data_dir` must exist. Call once, before `start`.
    pub fn init(self: *Updater, config: Config, data_dir: []const u8, environ: *const std.process.Environ.Map) !void {
        const arena = self.arena.allocator();
        self.config = config;
        self.environ = try environ.clone(std.heap.page_allocator);
        self.threaded = .init(std.heap.page_allocator, .{});
        const io = self.threaded.io();
        self.dir = try std.fs.path.join(arena, &.{ data_dir, "updates" });
        try std.Io.Dir.cwd().createDirPath(io, self.dir);
        self.exe = try std.process.executablePathAlloc(io, arena);
        const location = detect(io, arena, self.exe, &self.environ);
        self.target = location.target;
        self.status.kind = location.kind;
        self.initialized = true;
    }

    fn lock(self: *Updater) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn snapshot(self: *Updater) Status {
        self.lock();
        defer self.mutex.unlock();
        var copy = self.status;
        if (copy.phase == .downloading) copy.received = self.progress.load(.monotonic);
        return copy;
    }

    fn setPhase(self: *Updater, phase: Phase) void {
        self.lock();
        defer self.mutex.unlock();
        self.status.phase = phase;
    }

    fn fail(self: *Updater, failure: Failure) void {
        self.lock();
        defer self.mutex.unlock();
        self.status.phase = .failed;
        self.status.failure = failure;
    }

    /// Checks the feed and, with `download`, fetches a newer package. Returns
    /// false when a check is already running or an update is already waiting.
    pub fn start(self: *Updater, download: bool) bool {
        if (!self.initialized) return false;
        {
            self.lock();
            defer self.mutex.unlock();
            if (self.status.busy() or self.status.phase == .ready) return false;
            self.status.phase = .checking;
            self.status.failure = .none;
        }
        const thread = std.Thread.spawn(.{}, work, .{ self, download }) catch {
            self.fail(.storage);
            return false;
        };
        thread.detach();
        return true;
    }

    fn work(self: *Updater, download: bool) void {
        self.check(download) catch |err| self.fail(switch (err) {
            error.SignatureVerificationFailed, error.InvalidFeed, error.InvalidVersion => .invalid_feed,
            error.NoPackage => .no_package,
            error.BadPackage => .bad_package,
            error.Storage, error.OutOfMemory => .storage,
            else => .network,
        });
    }

    fn check(self: *Updater, download: bool) !void {
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();

        var body: std.Io.Writer.Allocating = .init(arena);
        try self.transfer(self.config.feed_url, &body.writer, max_feed_bytes);
        const feed = parseSignedFeed(arena, body.written(), self.config.public_key) catch return error.InvalidFeed;

        {
            self.lock();
            defer self.mutex.unlock();
            self.status.version_len = copyText(&self.status.version_buf, feed.version);
            self.status.notes_len = copyText(&self.status.notes_buf, feed.notes);
        }
        if (!try updates.newer(feed.version, self.config.current_version)) return self.setPhase(.current);

        const kind = self.status.kind;
        if (!kind.canInstall()) return self.setPhase(.available);
        var name_buf: [128]u8 = undefined;
        const name = try packageName(&name_buf, kind, feed.version);
        const asset = for (feed.assets) |asset| {
            if (std.mem.eql(u8, asset.name, name)) break asset;
        } else return error.NoPackage;
        if (!download) return self.setPhase(.available);
        try self.fetchPackage(arena, feed.version, asset);
    }

    fn fetchPackage(self: *Updater, arena: Allocator, version: []const u8, asset: Asset) !void {
        if (asset.size == 0 or asset.size > max_package_bytes) return error.InvalidFeed;
        var expected: [Sha256.digest_length]u8 = undefined;
        if (asset.sha256.len != expected.len * 2) return error.InvalidFeed;
        _ = std.fmt.hexToBytes(&expected, asset.sha256) catch return error.InvalidFeed;

        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        const final = try std.fs.path.join(self.arena.allocator(), &.{ self.dir, asset.name });
        // A package that was downloaded before but never installed is still good.
        if (!fileMatches(io, final, asset.size, expected)) {
            self.progress.store(0, .monotonic);
            {
                self.lock();
                defer self.mutex.unlock();
                self.status.phase = .downloading;
                self.status.total = asset.size;
            }
            self.removeOldPackages();
            const part = try std.fmt.allocPrint(arena, "{s}.part", .{final});
            const url = try std.fmt.allocPrint(arena, "{s}/v{s}/{s}", .{ self.config.download_base, version, asset.name });
            {
                var file = cwd.createFile(io, part, .{}) catch return error.Storage;
                defer file.close(io);
                var buffer: [64 * 1024]u8 = undefined;
                var writer = file.writer(io, &buffer);
                try self.transfer(url, &writer.interface, asset.size);
                writer.interface.flush() catch return error.Storage;
            }
            if (!fileMatches(io, part, asset.size, expected)) {
                cwd.deleteFile(io, part) catch {};
                return error.BadPackage;
            }
            cwd.rename(part, cwd, final, io) catch return error.Storage;
        }
        self.lock();
        defer self.mutex.unlock();
        self.package = final;
        self.package_sha256 = expected;
        self.package_size = asset.size;
        self.status.phase = .ready;
    }

    /// Only packages this updater names are removed.
    fn removeOldPackages(self: *Updater) void {
        const io = self.threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, self.dir, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            if (entry.kind == .file and std.mem.startsWith(u8, entry.name, "oars-native-v")) dir.deleteFile(io, entry.name) catch {};
        }
    }

    const Transfer = struct {
        received: std.atomic.Value(u64) = .init(0),
        done: std.atomic.Value(bool) = .init(false),
    };

    /// GETs `url` into `out`, giving up when more than `limit` bytes arrive or
    /// the connection stops making progress.
    fn transfer(self: *Updater, url: []const u8, out: *std.Io.Writer, limit: u64) !void {
        const io = self.threaded.io();
        var state: Transfer = .{};
        var future = try io.concurrent(receive, .{ self, url, out, limit, &state });
        var last: u64 = 0;
        var idle_ms: u64 = 0;
        while (!state.done.load(.acquire)) {
            std.Io.sleep(io, .fromMilliseconds(watch_interval_ms), .awake) catch {};
            const received = state.received.load(.monotonic);
            idle_ms = if (received == last) idle_ms + watch_interval_ms else 0;
            last = received;
            if (idle_ms >= stall_timeout_ms) {
                future.cancel(io) catch {};
                return error.Timeout;
            }
        }
        try future.await(io);
    }

    fn receive(self: *Updater, url: []const u8, out: *std.Io.Writer, limit: u64, state: *Transfer) anyerror!void {
        defer state.done.store(true, .release);
        const io = self.threaded.io();
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = io };
        defer client.deinit();
        try client.initDefaultProxies(scratch.allocator(), &self.environ);
        var request = try client.request(.GET, try std.Uri.parse(url), .{
            .keep_alive = false,
            .redirect_behavior = @enumFromInt(5),
            // Ask for the bytes as published, so sizes and hashes line up.
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer request.deinit();
        try request.sendBodiless();
        var redirect_buffer: [16 * 1024]u8 = undefined;
        var response = try request.receiveHead(&redirect_buffer);
        if (response.head.status != .ok) return error.HttpStatus;
        if (response.head.content_encoding != .identity) return error.HttpEncoding;
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        var received: u64 = 0;
        while (true) {
            // Returns whatever has arrived, so a slow transfer still counts as moving.
            const bytes = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return err,
            };
            received += bytes.len;
            if (received > limit) return error.BadPackage;
            out.writeAll(bytes) catch return error.Storage;
            reader.toss(bytes.len);
            state.received.store(received, .monotonic);
            self.progress.store(received, .monotonic);
        }
    }

    /// True when the last attempt to install this version did not work, so it
    /// is only tried again when the user asks.
    pub fn installFailedBefore(self: *Updater) bool {
        var buf: [32]u8 = undefined;
        const version = self.readMarker("install-failed", &buf) orelse return false;
        const status_now = self.snapshot();
        return std.mem.eql(u8, version, status_now.version());
    }

    /// The user asked to restart into this version, but another window was
    /// still open. The request stands until the version is installed.
    pub fn installDeferred(self: *Updater) bool {
        var buf: [32]u8 = undefined;
        const version = self.readMarker("install-deferred", &buf) orelse return false;
        if (!(updates.newer(version, self.config.current_version) catch false)) return false;
        const status_now = self.snapshot();
        return status_now.version_len == 0 or std.mem.eql(u8, version, status_now.version());
    }

    /// The install helpers leave these files, each holding a version.
    fn readMarker(self: *Updater, name: []const u8, buf: []u8) ?[]const u8 {
        if (!self.initialized) return null;
        const io = self.threaded.io();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}{c}{s}", .{ self.dir, std.fs.path.sep, name }) catch return null;
        const text = std.Io.Dir.cwd().readFile(io, path, buf) catch return null;
        return std.mem.trim(u8, text, " \r\n");
    }

    /// Hands a ready package to the install helper. The helper waits for this
    /// process to exit, so the caller must quit afterwards. Runs at most once.
    pub fn applyPending(self: *Updater, relaunch: bool) bool {
        if (!self.initialized or self.snapshot().phase != .ready) return false;
        if (self.applied.swap(true, .acq_rel)) return true;
        self.spawnHelper(relaunch) catch {
            self.applied.store(false, .release);
            self.fail(.install);
            return false;
        };
        return true;
    }

    fn spawnHelper(self: *Updater, relaunch: bool) !void {
        const io = self.threaded.io();
        // The file sat in a user-writable folder since it was verified.
        if (!fileMatches(io, self.package, self.package_size, self.package_sha256)) return error.BadPackage;

        // Windows uses a mutex in the helper instead.
        const posix = builtin.os.tag != .windows;
        const install_lock = if (posix) try lockInstall(io, if (self.status.kind == .mac_app)
            std.fs.path.dirname(self.target) orelse return error.BadPath
        else
            self.target) else null;
        // The helper has its own copy, which keeps the lock held.
        defer if (install_lock) |file| file.close(io);
        // Another closing window is already installing this package.
        if (posix and install_lock == null and !relaunch) return;

        var env = try self.environ.clone(std.heap.page_allocator);
        defer env.deinit();
        var pid_buf: [16]u8 = undefined;
        const pid: u32 = if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
        try env.put("OARS_UPDATE_PID", try std.fmt.bufPrint(&pid_buf, "{d}", .{pid}));
        try env.put("OARS_UPDATE_KIND", @tagName(self.status.kind));
        try env.put("OARS_UPDATE_FILE", self.package);
        try env.put("OARS_UPDATE_TARGET", self.target);
        try env.put("OARS_UPDATE_EXE", self.exe);
        try env.put("OARS_UPDATE_DIR", self.dir);
        try env.put("OARS_UPDATE_VERSION", self.status.version());
        try env.put("OARS_UPDATE_RELAUNCH", if (relaunch) "1" else "0");
        try env.put("OARS_UPDATE_LOCKED", if (install_lock == null) "0" else "1");

        var shell_buf: [std.fs.max_path_bytes]u8 = undefined;
        const argv: []const []const u8 = if (builtin.os.tag == .windows) &.{
            try std.fmt.bufPrint(&shell_buf, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{env.get("SystemRoot") orelse "C:\\Windows"}),
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            windows_helper,
        } else &.{ "/bin/sh", "-c", posix_helper };
        // The child is meant to outlive this process, so nothing waits for it.
        _ = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = self.dir },
            .environ_map = &env,
            .stdin = if (install_lock) |file| .{ .file = file } else .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = if (builtin.os.tag == .windows) null else 0,
            .create_no_window = true,
        });
    }
};

/// Locks an install folder against other install helpers, or returns null if
/// one holds it. The system drops the lock when the last copy of the handle
/// closes, so an interrupted helper cannot leave it behind.
fn lockInstall(io: std.Io, path: []const u8) !?std.Io.File {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    if (try file.tryLock(io, .exclusive)) return file;
    file.close(io);
    return null;
}

fn copyText(out: []u8, text: []const u8) usize {
    var len = @min(out.len, text.len);
    // Never cut a UTF-8 sequence in half.
    while (len > 0 and len < text.len and text[len] & 0xC0 == 0x80) len -= 1;
    @memcpy(out[0..len], text[0..len]);
    return len;
}

fn fileMatches(io: std.Io, path: []const u8, size: u64, expected: [Sha256.digest_length]u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    if (stat.size != size) return false;
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var hash = Sha256.init(.{});
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return false,
        };
        hash.update(bytes);
        reader.interface.toss(bytes.len);
    }
    return std.mem.eql(u8, &hash.finalResult(), &expected);
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn testEnvelope(arena: Allocator, pair: Ed25519.KeyPair, payload: []const u8) ![]const u8 {
    const signature = (try pair.sign(payload, null)).toBytes();
    var encoded: [std.base64.standard.Encoder.calcSize(signature.len)]u8 = undefined;
    const text = std.base64.standard.Encoder.encode(&encoded, &signature);
    return std.json.Stringify.valueAlloc(arena, .{ .payload = payload, .signature = text }, .{});
}

test "the embedded key matches the published key" {
    const io = testing.io;
    var buf: [128]u8 = undefined;
    const published = std.Io.Dir.cwd().readFile(io, "../../updates/public-key.ed25519", &buf) catch return error.SkipZigTest;
    try testing.expectEqualStrings((Config{}).public_key, std.mem.trim(u8, published, " \r\n"));
}

test "signed feed accepts only payloads signed by the expected key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pair = try Ed25519.KeyPair.generateDeterministic([_]u8{7} ** 32);
    const other = try Ed25519.KeyPair.generateDeterministic([_]u8{8} ** 32);
    var key_buf: [44]u8 = undefined;
    const key = std.base64.standard.Encoder.encode(&key_buf, &pair.public_key.toBytes());

    const payload = "{\"schema_version\":1,\"version\":\"9.9.9\",\"notes\":\"Hi\",\"assets\":[{\"name\":\"a\",\"size\":1,\"sha256\":\"00\"}]}";
    const good = try testEnvelope(arena, pair, payload);
    const feed = try parseSignedFeed(arena, good, key);
    try testing.expectEqualStrings("9.9.9", feed.version);
    try testing.expectEqual(1, feed.assets.len);

    const forged = try testEnvelope(arena, other, payload);
    try testing.expectError(error.SignatureVerificationFailed, parseSignedFeed(arena, forged, key));
    const altered = try std.mem.replaceOwned(u8, arena, good, "9.9.9", "9.9.8");
    try testing.expectError(error.SignatureVerificationFailed, parseSignedFeed(arena, altered, key));
    const schema = try testEnvelope(arena, pair, "{\"schema_version\":2,\"version\":\"9.9.9\",\"notes\":\"\",\"assets\":[]}");
    try testing.expectError(error.InvalidFeed, parseSignedFeed(arena, schema, key));
    const traversal = try testEnvelope(arena, pair, "{\"schema_version\":1,\"version\":\"../../x\",\"notes\":\"\",\"assets\":[]}");
    try testing.expectError(error.InvalidVersion, parseSignedFeed(arena, traversal, key));
}

test "the install location decides how to update" {
    // Set by scripts/test-windows-update.ps1, which installs each package first.
    const allocator = testing.allocator;
    var environ = try testing.environ.createMap(allocator);
    defer environ.deinit();
    const expected = environ.get("OARS_TEST_KIND") orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const location = detect(testing.io, arena.allocator(), environ.get("OARS_TEST_EXE").?, &environ);
    try testing.expectEqualStrings(expected, @tagName(location.kind));
}

test "the install lock lasts as long as the helper, even if it is killed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPathFile(io, ".", &path_buf)];

    const held = (try lockInstall(io, dir)).?;
    var helper = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 60" },
        .stdin = .{ .file = held },
        .stdout = .ignore,
        .stderr = .ignore,
    });
    held.close(io);
    const while_running = lockInstall(io, dir);
    helper.kill(io);
    try testing.expect(try while_running == null);
    const again = (try lockInstall(io, dir)).?;
    again.close(io);
}

test "a deferred restart stands only for the version the user chose" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPathFile(io, ".", &path_buf)];
    var updater: Updater = .{ .config = .{ .current_version = "1.0.0" }, .dir = dir, .initialized = true };
    updater.threaded = .init(testing.allocator, .{});
    defer updater.threaded.deinit();

    try testing.expect(!updater.installDeferred());
    try tmp.dir.writeFile(io, .{ .sub_path = "install-deferred", .data = "1.1.0" });
    try testing.expect(updater.installDeferred());
    updater.status.version_len = copyText(&updater.status.version_buf, "1.1.0");
    try testing.expect(updater.installDeferred());
    updater.status.version_len = copyText(&updater.status.version_buf, "1.2.0");
    try testing.expect(!updater.installDeferred());
    updater.status.version_len = 0;
    updater.config.current_version = "1.1.0";
    try testing.expect(!updater.installDeferred());
}

test "copyText keeps whole characters" {
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("abc", buf[0..copyText(&buf, "abcé")]);
}
