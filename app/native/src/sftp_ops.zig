const std = @import("std");
const core = @import("oars_core");
const ssh = core.ssh;
const sftpmod = core.sftp;

pub const max_list_entries: usize = 500;
pub const max_editor_bytes: usize = 32 * 1024;
const sftp_timeout_ms: i64 = 15_000;

pub const RemoteEntry = struct {
    name: []u8,
    display: []u8,
    kind: sftpmod.Kind,
    size: u64,
    mtime: u64,
    mode: [9]u8,

    pub fn deinit(self: *RemoteEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.display);
    }
};

pub const ListResult = struct {
    resolved_path: []u8,
    entries: []RemoteEntry,
    truncated: bool = false,

    pub fn deinit(self: *ListResult, allocator: std.mem.Allocator) void {
        allocator.free(self.resolved_path);
        for (self.entries) |*entry| entry.deinit(allocator);
        allocator.free(self.entries);
    }
};

pub const ReadResult = struct {
    data: []u8,
    mtime: u64,

    pub fn deinit(self: *ReadResult, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

pub const OpKind = enum {
    list,
    read,
    save,
    mkdir,
    rename,
    remove,
    upload,
    download,
};

pub const Request = struct {
    key: u64 = 0,
    kind: OpKind = .list,
    path: []u8 = &.{},
    path2: []u8 = &.{},
    data: []u8 = &.{},
    expected_mtime: ?u64 = null,

    pub fn deinit(self: *Request, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
        if (self.path2.len > 0) allocator.free(self.path2);
        if (self.data.len > 0) allocator.free(self.data);
        self.* = .{};
    }
};

pub const Response = struct {
    key: u64 = 0,
    kind: OpKind = .list,
    ok: bool = false,
    error_text: []u8 = &.{},
    resolved_path: []u8 = &.{},
    entries: []RemoteEntry = &.{},
    truncated: bool = false,
    file_data: []u8 = &.{},
    file_mtime: u64 = 0,
    bytes_transferred: u64 = 0,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        if (self.error_text.len > 0) allocator.free(self.error_text);
        if (self.resolved_path.len > 0) allocator.free(self.resolved_path);
        for (self.entries) |*entry| entry.deinit(allocator);
        if (self.entries.len > 0) allocator.free(self.entries);
        if (self.file_data.len > 0) allocator.free(self.file_data);
        self.* = .{};
    }
};

fn deadlineNow(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds + sftp_timeout_ms * std.time.ns_per_ms;
}

fn retry(io: std.Io, stop: *const std.atomic.Value(bool), deadline: i128) bool {
    if (stop.load(.acquire)) return false;
    if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline) return false;
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    return !stop.load(.acquire);
}

fn failMsg(allocator: std.mem.Allocator, session: *ssh.Session, prefix: []const u8) []u8 {
    var raw_buf: [256]u8 = undefined;
    const detail = session.lastErrorMessage(&raw_buf);
    if (detail.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}: {s}", .{ prefix, detail }) catch (allocator.dupe(u8, prefix) catch &.{});
    }
    return allocator.dupe(u8, prefix) catch &.{};
}

fn sftpOpen(
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    flags: c_ulong,
    mode: c_long,
    open_type: c_int,
    deadline: i128,
) ?*ssh.c.LIBSSH2_SFTP_HANDLE {
    while (true) {
        if (ssh.c.libssh2_sftp_open_ex(sftp, path_z.ptr, @intCast(path_z.len), flags, mode, open_type)) |handle| return handle;
        const rc = ssh.c.libssh2_session_last_errno(session.raw);
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return null;
        if (!retry(io, stop, deadline)) return null;
    }
}

fn sftpReaddir(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    handle: *ssh.c.LIBSSH2_SFTP_HANDLE,
    name_buf: []u8,
    attrs: *ssh.c.LIBSSH2_SFTP_ATTRIBUTES,
    deadline: i128,
) ?usize {
    while (true) {
        const rc = ssh.c.libssh2_sftp_readdir_ex(handle, name_buf.ptr, name_buf.len, null, 0, attrs);
        if (rc == 0) return 0;
        if (rc > 0) return @intCast(rc);
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return null;
        if (!retry(io, stop, deadline)) return null;
    }
}

fn sftpRead(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    handle: *ssh.c.LIBSSH2_SFTP_HANDLE,
    buf: []u8,
    deadline: i128,
) ?usize {
    while (true) {
        const rc = ssh.c.libssh2_sftp_read(handle, buf.ptr, buf.len);
        if (rc >= 0) return @intCast(rc);
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return null;
        if (!retry(io, stop, deadline)) return null;
    }
}

fn sftpWriteAll(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    handle: *ssh.c.LIBSSH2_SFTP_HANDLE,
    data: []const u8,
    deadline: i128,
) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = ssh.c.libssh2_sftp_write(handle, data.ptr + off, data.len - off);
        if (rc > 0) {
            off += @intCast(rc);
            continue;
        }
        if (rc == ssh.c.LIBSSH2_ERROR_EAGAIN) {
            if (!retry(io, stop, deadline)) return false;
            continue;
        }
        return false;
    }
    return true;
}

fn sftpLstat(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    attrs: *ssh.c.LIBSSH2_SFTP_ATTRIBUTES,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_stat_ex(sftp, path_z.ptr, @intCast(path_z.len), ssh.c.LIBSSH2_SFTP_LSTAT, attrs);
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn sftpFstat(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    handle: *ssh.c.LIBSSH2_SFTP_HANDLE,
    attrs: *ssh.c.LIBSSH2_SFTP_ATTRIBUTES,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_fstat_ex(handle, attrs, 0);
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn sftpRealpath(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    out: []u8,
    deadline: i128,
) ?usize {
    @memset(out, 0);
    while (true) {
        const rc = ssh.c.libssh2_sftp_symlink_ex(sftp, path_z.ptr, @intCast(path_z.len), out.ptr, @intCast(out.len), ssh.c.LIBSSH2_SFTP_REALPATH);
        if (rc >= 0) {
            const len: usize = @intCast(rc);
            if (len > 0) return len;
            return std.mem.indexOfScalar(u8, out, 0) orelse out.len;
        }
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return null;
        if (!retry(io, stop, deadline)) return null;
    }
}

fn sftpMkdir(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    mode: c_long,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_mkdir_ex(sftp, path_z.ptr, @intCast(path_z.len), mode);
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn sftpUnlink(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_unlink_ex(sftp, path_z.ptr, @intCast(path_z.len));
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn sftpRmdir(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path_z: [:0]const u8,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_rmdir_ex(sftp, path_z.ptr, @intCast(path_z.len));
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn sftpRename(
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    from_z: [:0]const u8,
    to_z: [:0]const u8,
    deadline: i128,
) bool {
    while (true) {
        const rc = ssh.c.libssh2_sftp_posix_rename_ex(sftp, from_z.ptr, @intCast(from_z.len), to_z.ptr, @intCast(to_z.len));
        if (rc == 0) return true;
        if (rc == ssh.c.LIBSSH2_ERROR_EAGAIN) {
            if (!retry(io, stop, deadline)) return false;
            continue;
        }
        break;
    }
    const flags = ssh.c.LIBSSH2_SFTP_RENAME_OVERWRITE | ssh.c.LIBSSH2_SFTP_RENAME_ATOMIC | ssh.c.LIBSSH2_SFTP_RENAME_NATIVE;
    while (true) {
        const rc = ssh.c.libssh2_sftp_rename_ex(sftp, from_z.ptr, @intCast(from_z.len), to_z.ptr, @intCast(to_z.len), flags);
        if (rc == 0) return true;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) return false;
        if (!retry(io, stop, deadline)) return false;
    }
}

fn entryLessThan(_: void, a: RemoteEntry, b: RemoteEntry) bool {
    if (a.kind == .dir and b.kind != .dir) return true;
    if (a.kind != .dir and b.kind == .dir) return false;
    return std.ascii.lessThanIgnoreCase(a.display, b.display);
}

fn removeRecursive(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    sftp: *ssh.c.LIBSSH2_SFTP,
    path: []const u8,
    depth: usize,
    deadline: i128,
) bool {
    if (depth > 64) return false;
    const path_z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(path_z);

    var attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
    if (!sftpLstat(io, stop, sftp, path_z, &attrs, deadline)) return false;
    if (sftpmod.kindFromMode(@intCast(attrs.permissions)) != .dir) {
        return sftpUnlink(io, stop, sftp, path_z, deadline);
    }

    const handle = sftpOpen(io, session, stop, sftp, path_z, 0, 0, ssh.c.LIBSSH2_SFTP_OPENDIR, deadline) orelse return false;
    var child_names: std.ArrayList([]u8) = .empty;
    defer {
        for (child_names.items) |name| allocator.free(name);
        child_names.deinit(allocator);
    }
    var name_buf: [4096]u8 = undefined;
    var child_attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
    while (true) {
        const n = sftpReaddir(io, stop, handle, &name_buf, &child_attrs, deadline) orelse {
            _ = ssh.c.libssh2_sftp_close_handle(handle);
            return false;
        };
        if (n == 0) break;
        const name = name_buf[0..n];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const owned = allocator.dupe(u8, name) catch {
            _ = ssh.c.libssh2_sftp_close_handle(handle);
            return false;
        };
        child_names.append(allocator, owned) catch {
            allocator.free(owned);
            _ = ssh.c.libssh2_sftp_close_handle(handle);
            return false;
        };
    }
    _ = ssh.c.libssh2_sftp_close_handle(handle);

    for (child_names.items) |name| {
        const child_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name }) catch return false;
        defer allocator.free(child_path);
        if (!removeRecursive(allocator, io, session, stop, sftp, child_path, depth + 1, deadline)) return false;
    }
    return sftpRmdir(io, stop, sftp, path_z, deadline);
}

pub fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    req: *const Request,
) Response {
    var resp = Response{ .key = req.key, .kind = req.kind };
    const sftp = session.sftpInit(io) catch {
        resp.error_text = allocator.dupe(u8, "SFTP subsystem unavailable") catch &.{};
        return resp;
    };
    const deadline = deadlineNow(io);

    switch (req.kind) {
        .list => {
            const raw_path = if (req.path.len == 0) "." else req.path;
            sftpmod.validatePath(raw_path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote path") catch &.{};
                return resp;
            };
            const req_z = allocator.dupeZ(u8, raw_path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(req_z);

            var resolved_buf: [4096]u8 = undefined;
            const resolved_slice = if (sftpRealpath(io, stop, sftp, req_z, &resolved_buf, deadline)) |len|
                resolved_buf[0..len]
            else
                raw_path;
            const resolved_z = allocator.dupeZ(u8, resolved_slice) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(resolved_z);

            const handle = sftpOpen(io, session, stop, sftp, resolved_z, 0, 0, ssh.c.LIBSSH2_SFTP_OPENDIR, deadline) orelse {
                resp.error_text = failMsg(allocator, session, "Cannot open directory");
                return resp;
            };
            defer _ = ssh.c.libssh2_sftp_close_handle(handle);

            var list: std.ArrayList(RemoteEntry) = .empty;
            errdefer {
                for (list.items) |*e| e.deinit(allocator);
                list.deinit(allocator);
            }
            var name_buf: [4096]u8 = undefined;
            var attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
            var truncated = false;
            while (true) {
                const n = sftpReaddir(io, stop, handle, &name_buf, &attrs, deadline) orelse {
                    for (list.items) |*e| e.deinit(allocator);
                    list.deinit(allocator);
                    resp.error_text = failMsg(allocator, session, "Cannot read directory");
                    return resp;
                };
                if (n == 0) break;
                const raw_name = name_buf[0..n];
                if (std.mem.eql(u8, raw_name, ".") or std.mem.eql(u8, raw_name, "..")) continue;
                if (list.items.len >= max_list_entries) {
                    truncated = true;
                    break;
                }
                const perms: u32 = @intCast(attrs.permissions);
                var mode_buf: [9]u8 = undefined;
                _ = sftpmod.modeString(perms, &mode_buf);
                const owned_name = allocator.dupe(u8, raw_name) catch {
                    resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                    return resp;
                };
                const display = sftpmod.displayName(allocator, raw_name) catch {
                    allocator.free(owned_name);
                    resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                    return resp;
                };
                list.append(allocator, .{
                    .name = owned_name,
                    .display = display,
                    .kind = sftpmod.kindFromMode(perms),
                    .size = attrs.filesize,
                    .mtime = attrs.mtime,
                    .mode = mode_buf,
                }) catch {
                    allocator.free(owned_name);
                    allocator.free(display);
                    resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                    return resp;
                };
            }
            std.mem.sort(RemoteEntry, list.items, {}, entryLessThan);
            resp.resolved_path = allocator.dupe(u8, resolved_slice) catch &.{};
            resp.entries = list.toOwnedSlice(allocator) catch &.{};
            resp.truncated = truncated;
            resp.ok = true;
            return resp;
        },
        .read => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote path") catch &.{};
                return resp;
            };
            const path_z = allocator.dupeZ(u8, req.path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(path_z);

            const handle = sftpOpen(io, session, stop, sftp, path_z, ssh.c.LIBSSH2_FXF_READ, 0, ssh.c.LIBSSH2_SFTP_OPENFILE, deadline) orelse {
                resp.error_text = failMsg(allocator, session, "Cannot open file");
                return resp;
            };
            defer _ = ssh.c.libssh2_sftp_close_handle(handle);

            var attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
            if (sftpFstat(io, stop, handle, &attrs, deadline)) {
                resp.file_mtime = attrs.mtime;
                if ((attrs.flags & ssh.c.LIBSSH2_SFTP_ATTR_SIZE) != 0 and attrs.filesize > max_editor_bytes) {
                    resp.error_text = allocator.dupe(u8, "File exceeds 32 KB inline editor limit; download it instead") catch &.{};
                    return resp;
                }
            }

            var out: std.ArrayList(u8) = .empty;
            var chunk: [8192]u8 = undefined;
            while (true) {
                const n = sftpRead(io, stop, handle, &chunk, deadline) orelse {
                    out.deinit(allocator);
                    resp.error_text = failMsg(allocator, session, "Cannot read file");
                    return resp;
                };
                if (n == 0) break;
                if (out.items.len + n > max_editor_bytes) {
                    out.deinit(allocator);
                    resp.error_text = allocator.dupe(u8, "File exceeds 32 KB inline editor limit; download it instead") catch &.{};
                    return resp;
                }
                out.appendSlice(allocator, chunk[0..n]) catch {
                    out.deinit(allocator);
                    resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                    return resp;
                };
            }
            if (std.mem.indexOfScalar(u8, out.items, 0) != null) {
                out.deinit(allocator);
                resp.error_text = allocator.dupe(u8, "Binary file cannot be edited inline; download it instead") catch &.{};
                return resp;
            }
            resp.resolved_path = allocator.dupe(u8, req.path) catch &.{};
            resp.file_data = out.toOwnedSlice(allocator) catch &.{};
            resp.ok = true;
            return resp;
        },
        .save => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote path") catch &.{};
                return resp;
            };
            const path_z = allocator.dupeZ(u8, req.path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(path_z);

            if (req.expected_mtime) |want| {
                var attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
                if (sftpLstat(io, stop, sftp, path_z, &attrs, deadline) and attrs.mtime != want) {
                    resp.error_text = allocator.dupe(u8, "Conflict: file changed on the server; reopen before saving") catch &.{};
                    return resp;
                }
            }

            var rand_bytes: [8]u8 = undefined;
            std.Io.randomSecure(io, &rand_bytes) catch @memset(&rand_bytes, 0x5a);
            const hex = std.fmt.bytesToHex(rand_bytes, .lower);
            const tmp = std.fmt.allocPrint(allocator, "{s}.oars-tmp-{s}", .{ req.path, hex }) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(tmp);
            const tmp_z = allocator.dupeZ(u8, tmp) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(tmp_z);

            const handle = sftpOpen(
                io,
                session,
                stop,
                sftp,
                tmp_z,
                ssh.c.LIBSSH2_FXF_WRITE | ssh.c.LIBSSH2_FXF_CREAT | ssh.c.LIBSSH2_FXF_TRUNC,
                0o600,
                ssh.c.LIBSSH2_SFTP_OPENFILE,
                deadline,
            ) orelse {
                resp.error_text = failMsg(allocator, session, "Cannot create temp file");
                return resp;
            };
            const wrote = sftpWriteAll(io, stop, handle, req.data, deadline);
            _ = ssh.c.libssh2_sftp_close_handle(handle);
            if (!wrote) {
                _ = sftpUnlink(io, stop, sftp, tmp_z, deadline);
                resp.error_text = failMsg(allocator, session, "Cannot write file");
                return resp;
            }
            if (!sftpRename(io, stop, sftp, tmp_z, path_z, deadline)) {
                _ = sftpUnlink(io, stop, sftp, tmp_z, deadline);
                resp.error_text = failMsg(allocator, session, "Atomic save failed");
                return resp;
            }
            var after_attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
            if (sftpLstat(io, stop, sftp, path_z, &after_attrs, deadline)) {
                resp.file_mtime = after_attrs.mtime;
            }
            resp.resolved_path = allocator.dupe(u8, req.path) catch &.{};
            resp.bytes_transferred = req.data.len;
            resp.ok = true;
            return resp;
        },
        .mkdir => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid directory path") catch &.{};
                return resp;
            };
            const path_z = allocator.dupeZ(u8, req.path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(path_z);
            if (!sftpMkdir(io, stop, sftp, path_z, 0o755, deadline)) {
                resp.error_text = failMsg(allocator, session, "Cannot create folder");
                return resp;
            }
            resp.ok = true;
            return resp;
        },
        .rename => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid source path") catch &.{};
                return resp;
            };
            sftpmod.validatePath(req.path2) catch {
                resp.error_text = allocator.dupe(u8, "Invalid destination path") catch &.{};
                return resp;
            };
            const from_z = allocator.dupeZ(u8, req.path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(from_z);
            const to_z = allocator.dupeZ(u8, req.path2) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(to_z);
            if (!sftpRename(io, stop, sftp, from_z, to_z, deadline)) {
                resp.error_text = failMsg(allocator, session, "Cannot rename");
                return resp;
            }
            resp.ok = true;
            return resp;
        },
        .remove => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote path") catch &.{};
                return resp;
            };
            if (!removeRecursive(allocator, io, session, stop, sftp, req.path, 0, deadline)) {
                resp.error_text = failMsg(allocator, session, "Cannot delete");
                return resp;
            }
            resp.ok = true;
            return resp;
        },
        .upload => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid local path") catch &.{};
                return resp;
            };
            sftpmod.validatePath(req.path2) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote destination") catch &.{};
                return resp;
            };
            var local_file = std.Io.Dir.openFileAbsolute(io, req.path, .{}) catch {
                resp.error_text = allocator.dupe(u8, "Cannot open local file") catch &.{};
                return resp;
            };
            defer local_file.close(io);

            const partial = std.fmt.allocPrint(allocator, "{s}.partial", .{req.path2}) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(partial);
            const partial_z = allocator.dupeZ(u8, partial) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(partial_z);
            const dest_z = allocator.dupeZ(u8, req.path2) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(dest_z);

            const handle = sftpOpen(
                io,
                session,
                stop,
                sftp,
                partial_z,
                ssh.c.LIBSSH2_FXF_WRITE | ssh.c.LIBSSH2_FXF_CREAT | ssh.c.LIBSSH2_FXF_TRUNC,
                0o644,
                ssh.c.LIBSSH2_SFTP_OPENFILE,
                deadline,
            ) orelse {
                resp.error_text = failMsg(allocator, session, "Cannot create remote file");
                return resp;
            };

            var buf: [sftpmod.chunk_size]u8 = undefined;
            var total: u64 = 0;
            var offset: u64 = 0;
            while (true) {
                const n = local_file.readPositionalAll(io, &buf, offset) catch {
                    _ = ssh.c.libssh2_sftp_close_handle(handle);
                    _ = sftpUnlink(io, stop, sftp, partial_z, deadline);
                    resp.error_text = allocator.dupe(u8, "Cannot read local file") catch &.{};
                    return resp;
                };
                if (n == 0) break;
                offset += n;
                if (!sftpWriteAll(io, stop, handle, buf[0..n], deadlineNow(io))) {
                    _ = ssh.c.libssh2_sftp_close_handle(handle);
                    _ = sftpUnlink(io, stop, sftp, partial_z, deadlineNow(io));
                    resp.error_text = failMsg(allocator, session, "Upload write failed");
                    return resp;
                }
                total += n;
            }
            _ = ssh.c.libssh2_sftp_close_handle(handle);
            if (!sftpRename(io, stop, sftp, partial_z, dest_z, deadlineNow(io))) {
                _ = sftpUnlink(io, stop, sftp, partial_z, deadlineNow(io));
                resp.error_text = failMsg(allocator, session, "Cannot finalize upload");
                return resp;
            }
            resp.bytes_transferred = total;
            resp.ok = true;
            return resp;
        },
        .download => {
            sftpmod.validatePath(req.path) catch {
                resp.error_text = allocator.dupe(u8, "Invalid remote path") catch &.{};
                return resp;
            };
            sftpmod.validatePath(req.path2) catch {
                resp.error_text = allocator.dupe(u8, "Invalid local destination") catch &.{};
                return resp;
            };
            const remote_z = allocator.dupeZ(u8, req.path) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(remote_z);

            const handle = sftpOpen(io, session, stop, sftp, remote_z, ssh.c.LIBSSH2_FXF_READ, 0, ssh.c.LIBSSH2_SFTP_OPENFILE, deadline) orelse {
                resp.error_text = failMsg(allocator, session, "Cannot open remote file");
                return resp;
            };
            defer _ = ssh.c.libssh2_sftp_close_handle(handle);

            const partial = std.fmt.allocPrint(allocator, "{s}.partial", .{req.path2}) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            defer allocator.free(partial);

            var local_file = std.Io.Dir.createFileAbsolute(io, partial, .{ .truncate = true }) catch {
                resp.error_text = allocator.dupe(u8, "Cannot create local file") catch &.{};
                return resp;
            };
            var buf: [sftpmod.chunk_size]u8 = undefined;
            var total: u64 = 0;
            while (true) {
                const n = sftpRead(io, stop, handle, &buf, deadlineNow(io)) orelse {
                    local_file.close(io);
                    std.Io.Dir.deleteFileAbsolute(io, partial) catch {};
                    resp.error_text = failMsg(allocator, session, "Download read failed");
                    return resp;
                };
                if (n == 0) break;
                local_file.writeStreamingAll(io, buf[0..n]) catch {
                    local_file.close(io);
                    std.Io.Dir.deleteFileAbsolute(io, partial) catch {};
                    resp.error_text = allocator.dupe(u8, "Cannot write local file") catch &.{};
                    return resp;
                };
                total += n;
            }
            local_file.close(io);

            std.Io.Dir.renameAbsolute(partial, req.path2, io) catch {
                std.Io.Dir.deleteFileAbsolute(io, partial) catch {};
                resp.error_text = allocator.dupe(u8, "Cannot finalize downloaded file") catch &.{};
                return resp;
            };
            resp.bytes_transferred = total;
            resp.ok = true;
            return resp;
        },
    }
}

pub fn formatSize(bytes: u64, out: *[24]u8) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(out, "{d} B", .{bytes}) catch "0 B";
    if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(out, "{d:.1} KB", .{kb}) catch "0 KB";
    }
    if (bytes < 1024 * 1024 * 1024) {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(out, "{d:.1} MB", .{mb}) catch "0 MB";
    }
    const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
    return std.fmt.bufPrint(out, "{d:.1} GB", .{gb}) catch "0 GB";
}

pub fn joinRemotePath(dir: []const u8, name: []const u8, out: []u8) []const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) {
        const len = @min(name.len, out.len);
        @memcpy(out[0..len], name[0..len]);
        return out[0..len];
    }
    if (std.mem.eql(u8, dir, "/")) {
        return std.fmt.bufPrint(out, "/{s}", .{name}) catch "";
    }
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    return std.fmt.bufPrint(out, "{s}/{s}", .{ trimmed, name }) catch "";
}

pub fn parentRemotePath(path: []const u8) []const u8 {
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return "/";
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return "/";
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return ".";
    if (slash == 0) return "/";
    return trimmed[0..slash];
}
