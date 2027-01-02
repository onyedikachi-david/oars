//! UI-ready security, access management, backups, encrypted vault, and updates
//! facade for Oars Native.
//!
//! Wraps `core.sshkeys`, `core.keygen`, `core.keyjobs`, `core.sshd_policy`,
//! `core.access`, `core.backup`, `core.vault`, `core.crypto`, `core.updates`,
//! and `core.shellquote` with owned view structs, safe POSIX shell command
//! builders, reviewed multi-step plans, and conflict-checked mutations.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("oars_core");

pub const sshkeys = core.sshkeys;
pub const keygen = core.keygen;
pub const keyjobs = core.keyjobs;
pub const sshd_policy = core.sshd_policy;
pub const access = core.access;
pub const backup = core.backup;
pub const vault = core.vault;
pub const crypto = core.crypto;
pub const updates = core.updates;
pub const shellquote = core.shellquote;

pub const Error = error{
    InvalidPath,
    InvalidUser,
    InvalidFingerprint,
    InvalidKey,
    DuplicateKey,
    KeyNotFound,
    Conflict,
    InvalidDropInName,
    NoHardeningRules,
    InvalidRestoreDir,
    OutOfMemory,
};

fn hasControlChars(s: []const u8) bool {
    for (s) |ch| {
        if (ch == 0 or ch < 0x20 or ch == 0x7f) return true;
    }
    return false;
}

fn validateRemotePath(path: []const u8) Error!void {
    if (path.len == 0 or path.len > 4096) return error.InvalidPath;
    if (hasControlChars(path)) return error.InvalidPath;
}

/// Builds an atomic remote file write command using base64 payload + temp file
/// + chmod 0600 + `mv -f` so partial writes never corrupt authorized_keys or
/// sshd drop-in configs.
fn buildAtomicWriteCommand(
    allocator: std.mem.Allocator,
    target_path: []const u8,
    content: []const u8,
    file_mode: []const u8,
    ensure_parent_mode: ?[]const u8,
) ![]u8 {
    try validateRemotePath(target_path);
    const b64_len = std.base64.standard.Encoder.calcSize(content.len);
    const b64 = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, content);

    const q_target = try shellquote.quote(allocator, target_path);
    defer allocator.free(q_target);
    const q_b64 = try shellquote.quote(allocator, b64);
    defer allocator.free(q_b64);

    if (ensure_parent_mode) |dir_mode| {
        return std.fmt.allocPrint(
            allocator,
            "umask 077 && d=$(dirname {s}) && mkdir -p \"$d\" && chmod {s} \"$d\" && tmp=\"{s}.oars-tmp.$$\" && printf '%s' {s} | base64 -d > \"$tmp\" && chmod {s} \"$tmp\" && mv -f \"$tmp\" {s}",
            .{ q_target, dir_mode, target_path, q_b64, file_mode, q_target },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "umask 077 && tmp=$(mktemp) && trap 'rm -f \"$tmp\"' EXIT && printf '%s' {s} | base64 -d > \"$tmp\" && chmod {s} \"$tmp\" && mv -f \"$tmp\" {s}",
        .{ q_b64, file_mode, q_target },
    );
}

// ============================================================================
// 1. SSH Keys (`sshkeys`, `keygen`, `keyjobs`)
// ============================================================================

pub const SshKeySummary = struct {
    line_index: usize,
    parsed: bool,
    key_type: []u8,
    fingerprint_sha256: []u8,
    bits: ?u16 = null,
    comment: []u8,
    options: []u8,
    line_hash: []u8,
    policy_level: []u8,
    policy_detail: []u8,
    error_text: []u8,
    raw: []u8,

    pub fn deinit(self: *SshKeySummary, allocator: std.mem.Allocator) void {
        allocator.free(self.key_type);
        allocator.free(self.fingerprint_sha256);
        allocator.free(self.comment);
        allocator.free(self.options);
        allocator.free(self.line_hash);
        allocator.free(self.policy_level);
        allocator.free(self.policy_detail);
        allocator.free(self.error_text);
        allocator.free(self.raw);
    }
};

pub const AuthorizedKeysView = struct {
    source_path: []u8,
    file_sha256: []u8,
    keys: []SshKeySummary,
    valid_count: usize = 0,
    malformed_count: usize = 0,

    pub fn deinit(self: *AuthorizedKeysView, allocator: std.mem.Allocator) void {
        allocator.free(self.source_path);
        allocator.free(self.file_sha256);
        for (self.keys) |*k| k.deinit(allocator);
        allocator.free(self.keys);
    }
};

pub const KeyMutationAction = enum {
    add,
    revoke,
    rotate,

    pub fn jsonName(self: KeyMutationAction) []const u8 {
        return @tagName(self);
    }
};

pub const KeyMutationPlan = struct {
    action: KeyMutationAction,
    source_path: []u8,
    before_sha256: []u8,
    after_sha256: []u8,
    fingerprint_sha256: []u8,
    updated_content: []u8,
    command: []u8,

    pub fn deinit(self: *KeyMutationPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.source_path);
        allocator.free(self.before_sha256);
        allocator.free(self.after_sha256);
        allocator.free(self.fingerprint_sha256);
        allocator.free(self.updated_content);
        allocator.free(self.command);
    }
};

pub const StepView = struct {
    id: []const u8,
    state: []const u8,
    error_text: []u8,

    pub fn deinit(self: *StepView, allocator: std.mem.Allocator) void {
        allocator.free(self.error_text);
    }
};

pub const KeyJobSnapshot = struct {
    id: []u8,
    operation_id: []u8,
    server_id: []u8,
    kind: []const u8,
    state: []const u8,
    source_path: []u8,
    steps: []StepView,
    completed_steps: usize = 0,
    total_steps: usize = 0,
    result_json: []u8,

    pub fn deinit(self: *KeyJobSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.operation_id);
        allocator.free(self.server_id);
        allocator.free(self.source_path);
        for (self.steps) |*s| s.deinit(allocator);
        allocator.free(self.steps);
        allocator.free(self.result_json);
    }
};

/// Parses an `authorized_keys` file into UI-ready key summaries with
/// fingerprints, bit lengths, line hashes, and typed policy assessments.
pub fn parseAuthorizedKeys(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    content: []const u8,
) !AuthorizedKeysView {
    try validateRemotePath(source_path);
    var parsed = try sshkeys.parse(allocator, content);
    defer parsed.deinit(allocator);

    const file_hash = try sshkeys.fileSha256(allocator, content);
    errdefer allocator.free(file_hash);
    const owned_source = try allocator.dupe(u8, source_path);
    errdefer allocator.free(owned_source);

    var summaries: std.ArrayList(SshKeySummary) = .empty;
    errdefer {
        for (summaries.items) |*item| item.deinit(allocator);
        summaries.deinit(allocator);
    }

    var valid_count: usize = 0;
    var malformed_count: usize = 0;
    for (parsed.keys) |*k| {
        const policy = keyjobs.assessKeyPolicy(k.options);
        if (k.parsed) valid_count += 1 else malformed_count += 1;
        var row = SshKeySummary{
            .line_index = k.line_index,
            .parsed = k.parsed,
            .key_type = try allocator.dupe(u8, k.key_type),
            .fingerprint_sha256 = try allocator.dupe(u8, k.fingerprint_sha256),
            .bits = k.bits,
            .comment = try allocator.dupe(u8, k.comment),
            .options = try allocator.dupe(u8, k.options),
            .line_hash = try allocator.dupe(u8, k.line_hash),
            .policy_level = try allocator.dupe(u8, if (k.parsed) policy.level else "weak"),
            .policy_detail = try allocator.dupe(u8, if (k.parsed) policy.detail else "Malformed row: no mutation allowed"),
            .error_text = try allocator.dupe(u8, k.@"error"),
            .raw = try allocator.dupe(u8, k.raw),
        };
        errdefer row.deinit(allocator);
        try summaries.append(allocator, row);
    }

    return .{
        .source_path = owned_source,
        .file_sha256 = file_hash,
        .keys = try summaries.toOwnedSlice(allocator),
        .valid_count = valid_count,
        .malformed_count = malformed_count,
    };
}

/// Generates a local Ed25519 keypair via `core.keygen` (no-clobber install,
/// 0600 private key verification, PTY passphrase feeding).
pub fn generateEd25519Keypair(
    io: std.Io,
    allocator: std.mem.Allocator,
    destination: []const u8,
    comment: ?[]const u8,
    passphrase: ?[]const u8,
    cancel: ?*std.atomic.Value(bool),
) keygen.KeygenError!keygen.Generated {
    return keygen.generate(io, allocator, .{
        .destination = destination,
        .comment = comment,
        .passphrase = passphrase,
        .cancel = cancel,
    });
}

/// Builds a read-only shell command to fetch an `authorized_keys` file
/// (succeeding with empty stdout if the file does not yet exist).
pub fn buildReadAuthorizedKeysCommand(allocator: std.mem.Allocator, source_path: []const u8) ![]u8 {
    try validateRemotePath(source_path);
    const q = try shellquote.quote(allocator, source_path);
    defer allocator.free(q);
    return std.fmt.allocPrint(allocator, "if [ -f {s} ]; then cat {s}; fi", .{ q, q });
}

/// Builds a reviewed add-key mutation plan: normalizes the public key,
/// rejects duplicate fingerprints in the same source, appends cleanly with
/// optional key-level options, and prepares an atomic POSIX update command.
pub fn buildAddKeyPlan(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    existing_content: []const u8,
    public_key_text: []const u8,
    comment_override: ?[]const u8,
    options_prefix: ?[]const u8,
) !KeyMutationPlan {
    try validateRemotePath(source_path);
    var parsed = try sshkeys.parse(allocator, existing_content);
    defer parsed.deinit(allocator);

    const normalized = sshkeys.normalizePublicKey(allocator, public_key_text, comment_override) catch return error.InvalidKey;
    defer allocator.free(normalized.line);
    errdefer allocator.free(normalized.fingerprint_sha256);

    if (sshkeys.findByFingerprint(&parsed, normalized.fingerprint_sha256) != null) {
        return error.DuplicateKey;
    }

    const line_to_append: []u8 = if (options_prefix) |opts| blk: {
        const trimmed = std.mem.trim(u8, opts, " \t");
        if (trimmed.len == 0) break :blk try allocator.dupe(u8, normalized.line);
        if (hasControlChars(trimmed)) return error.InvalidKey;
        break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ trimmed, normalized.line });
    } else try allocator.dupe(u8, normalized.line);
    defer allocator.free(line_to_append);

    const before_sha = try sshkeys.fileSha256(allocator, existing_content);
    errdefer allocator.free(before_sha);
    const updated = try sshkeys.appendLine(allocator, existing_content, line_to_append);
    errdefer allocator.free(updated);
    const after_sha = try sshkeys.fileSha256(allocator, updated);
    errdefer allocator.free(after_sha);
    const cmd = try buildAtomicWriteCommand(allocator, source_path, updated, "600", "700");
    errdefer allocator.free(cmd);

    return .{
        .action = .add,
        .source_path = try allocator.dupe(u8, source_path),
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .fingerprint_sha256 = normalized.fingerprint_sha256,
        .updated_content = updated,
        .command = cmd,
    };
}

/// Builds a conflict-checked revoke-key mutation plan. Verifies both the
/// whole-file SHA-256 and the target line's hash before removing the key.
pub fn buildRevokeKeyPlan(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    existing_content: []const u8,
    expected_file_sha256: []const u8,
    target_fingerprint: []const u8,
    expected_line_hash: []const u8,
) !KeyMutationPlan {
    try validateRemotePath(source_path);
    const before_sha = try sshkeys.fileSha256(allocator, existing_content);
    errdefer allocator.free(before_sha);
    if (expected_file_sha256.len > 0 and !std.mem.eql(u8, before_sha, expected_file_sha256)) {
        return error.Conflict;
    }

    var parsed = try sshkeys.parse(allocator, existing_content);
    defer parsed.deinit(allocator);

    var target_line: ?usize = null;
    for (parsed.keys) |*k| {
        if (!k.parsed) continue;
        if (!std.mem.eql(u8, k.fingerprint_sha256, target_fingerprint)) continue;
        if (expected_line_hash.len > 0 and !std.mem.eql(u8, k.line_hash, expected_line_hash)) {
            return error.Conflict;
        }
        target_line = k.line_index;
        break;
    }
    const line_idx = target_line orelse return error.KeyNotFound;

    const updated = try sshkeys.rewrite(allocator, &parsed, line_idx, null);
    errdefer allocator.free(updated);
    const after_sha = try sshkeys.fileSha256(allocator, updated);
    errdefer allocator.free(after_sha);
    const cmd = try buildAtomicWriteCommand(allocator, source_path, updated, "600", "700");
    errdefer allocator.free(cmd);

    return .{
        .action = .revoke,
        .source_path = try allocator.dupe(u8, source_path),
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .fingerprint_sha256 = try allocator.dupe(u8, target_fingerprint),
        .updated_content = updated,
        .command = cmd,
    };
}

/// Builds a conflict-checked rotate-key mutation plan, replacing the target
/// line with the normalized replacement key (optionally preserving the old
/// key's options prefix such as `restrict,command="..."`).
pub fn buildRotateKeyPlan(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    existing_content: []const u8,
    expected_file_sha256: []const u8,
    old_fingerprint: []const u8,
    expected_line_hash: []const u8,
    new_public_key: []const u8,
    comment_override: ?[]const u8,
    preserve_options: bool,
) !KeyMutationPlan {
    try validateRemotePath(source_path);
    const before_sha = try sshkeys.fileSha256(allocator, existing_content);
    errdefer allocator.free(before_sha);
    if (expected_file_sha256.len > 0 and !std.mem.eql(u8, before_sha, expected_file_sha256)) {
        return error.Conflict;
    }

    var parsed = try sshkeys.parse(allocator, existing_content);
    defer parsed.deinit(allocator);

    var matched: ?*const sshkeys.Key = null;
    for (parsed.keys) |*k| {
        if (!k.parsed) continue;
        if (!std.mem.eql(u8, k.fingerprint_sha256, old_fingerprint)) continue;
        if (expected_line_hash.len > 0 and !std.mem.eql(u8, k.line_hash, expected_line_hash)) {
            return error.Conflict;
        }
        matched = k;
        break;
    }
    const target = matched orelse return error.KeyNotFound;

    const normalized = sshkeys.normalizePublicKey(allocator, new_public_key, comment_override) catch return error.InvalidKey;
    defer allocator.free(normalized.line);
    errdefer allocator.free(normalized.fingerprint_sha256);

    const replacement_line: []u8 = if (preserve_options and target.options.len > 0)
        try std.fmt.allocPrint(allocator, "{s} {s}", .{ target.options, normalized.line })
    else
        try allocator.dupe(u8, normalized.line);
    defer allocator.free(replacement_line);

    const updated = try sshkeys.rewrite(allocator, &parsed, target.line_index, replacement_line);
    errdefer allocator.free(updated);
    const after_sha = try sshkeys.fileSha256(allocator, updated);
    errdefer allocator.free(after_sha);
    const cmd = try buildAtomicWriteCommand(allocator, source_path, updated, "600", "700");
    errdefer allocator.free(cmd);

    return .{
        .action = .rotate,
        .source_path = try allocator.dupe(u8, source_path),
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .fingerprint_sha256 = normalized.fingerprint_sha256,
        .updated_content = updated,
        .command = cmd,
    };
}

/// Copies a `core.keyjobs.Job` into an owned UI-ready status snapshot.
pub fn createKeyJobStatus(allocator: std.mem.Allocator, job: *const keyjobs.Job) !KeyJobSnapshot {
    var steps = try allocator.alloc(StepView, job.steps.len);
    var init_count: usize = 0;
    errdefer {
        for (steps[0..init_count]) |*s| s.deinit(allocator);
        allocator.free(steps);
    }
    var completed: usize = 0;
    for (job.steps, 0..) |step, i| {
        if (step.state == .done) completed += 1;
        steps[i] = .{
            .id = step.id,
            .state = step.state.jsonName(),
            .error_text = try allocator.dupe(u8, step.@"error" orelse ""),
        };
        init_count += 1;
    }

    const id = try allocator.dupe(u8, job.id);
    errdefer allocator.free(id);
    const op_id = try allocator.dupe(u8, job.operation_id);
    errdefer allocator.free(op_id);
    const server_id = try allocator.dupe(u8, job.server_id);
    errdefer allocator.free(server_id);
    const source_path = try allocator.dupe(u8, job.source_path);
    errdefer allocator.free(source_path);
    const result_json = try allocator.dupe(u8, job.result_json orelse "");

    return .{
        .id = id,
        .operation_id = op_id,
        .server_id = server_id,
        .kind = job.kind.auditName(),
        .state = job.state.jsonName(),
        .source_path = source_path,
        .steps = steps,
        .completed_steps = completed,
        .total_steps = job.steps.len,
        .result_json = result_json,
    };
}

/// Formats a concise one-line status string for native progress bars.
pub fn buildKeyJobProgressLine(job: *const keyjobs.Job, out: []u8) []const u8 {
    var done: usize = 0;
    for (job.steps) |s| {
        if (s.state == .done) done += 1;
    }
    return std.fmt.bufPrint(out, "{s}: {s} ({d}/{d})", .{
        job.kind.auditName(),
        job.state.jsonName(),
        done,
        job.steps.len,
    }) catch "";
}

// ============================================================================
// 2. Access Management (`access`, `sshd_policy`)
// ============================================================================

pub const RemoteUserInfo = struct {
    name: []u8,
    uid: u32,
    home: []u8,
    shell: []u8,
    sudo: []const u8,

    pub fn deinit(self: *RemoteUserInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.home);
        allocator.free(self.shell);
    }
};

pub const RemoteUsersReport = struct {
    users: []RemoteUserInfo,
    skipped_nologin: [][]const u8,
    connected_sudo: []const u8,

    pub fn deinit(self: *RemoteUsersReport, allocator: std.mem.Allocator) void {
        for (self.users) |*u| u.deinit(allocator);
        allocator.free(self.users);
        for (self.skipped_nologin) |n| allocator.free(n);
        allocator.free(self.skipped_nologin);
    }
};

pub const SshdAuditSummary = struct {
    pubkey_authentication: ?bool,
    static_sources: [][]const u8,
    dynamic_sources: []sshd_policy.DynamicSource,
    warnings: [][]const u8,
    forces_partial_coverage: bool,

    pub fn deinit(self: *SshdAuditSummary, allocator: std.mem.Allocator) void {
        for (self.static_sources) |s| allocator.free(s);
        allocator.free(self.static_sources);
        for (self.dynamic_sources) |d| {
            allocator.free(d.key);
            allocator.free(d.value);
        }
        allocator.free(self.dynamic_sources);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
    }
};

pub const HardeningRule = enum {
    disable_password_auth,
    disable_root_password,
    disable_root_login,
    require_pubkey_auth,
    disable_empty_passwords,
    set_max_auth_tries,

    pub fn directive(self: HardeningRule) []const u8 {
        return switch (self) {
            .disable_password_auth => "PasswordAuthentication no",
            .disable_root_password => "PermitRootLogin prohibit-password",
            .disable_root_login => "PermitRootLogin no",
            .require_pubkey_auth => "PubkeyAuthentication yes",
            .disable_empty_passwords => "PermitEmptyPasswords no",
            .set_max_auth_tries => "MaxAuthTries 3",
        };
    }

    pub fn effectSummary(self: HardeningRule) []const u8 {
        return switch (self) {
            .disable_password_auth => "Disable SSH password authentication (key-based login only)",
            .disable_root_password => "Allow root login only via SSH keys (prohibit-password)",
            .disable_root_login => "Disable all direct SSH logins for root",
            .require_pubkey_auth => "Ensure public-key authentication is explicitly enabled",
            .disable_empty_passwords => "Reject empty passwords",
            .set_max_auth_tries => "Limit authentication attempts per connection to 3",
        };
    }
};

pub const AccessPlanKind = enum {
    onboard,
    offboard,
    harden_sshd,

    pub fn jsonName(self: AccessPlanKind) []const u8 {
        return @tagName(self);
    }
};

pub const ReviewedAccessPlan = struct {
    kind: AccessPlanKind,
    summary: []u8,
    target_user: []u8,
    commands: [][]u8,
    effects: [][]u8,
    warnings: [][]u8,
    requires_root: bool,

    pub fn deinit(self: *ReviewedAccessPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.summary);
        allocator.free(self.target_user);
        for (self.commands) |c| allocator.free(c);
        allocator.free(self.commands);
        for (self.effects) |e| allocator.free(e);
        allocator.free(self.effects);
        for (self.warnings) |w| allocator.free(w);
        allocator.free(self.warnings);
    }
};

/// Parses `getent passwd` output and `LC_ALL=C sudo -n -ll` output into
/// login accounts, skipped nologin accounts, and sudo privilege level.
pub fn parseRemoteUsers(
    allocator: std.mem.Allocator,
    passwd_output: []const u8,
    connected_user: ?[]const u8,
    sudo_exit: i32,
    sudo_output: []const u8,
) !RemoteUsersReport {
    const entries = try access.parsePasswd(allocator, passwd_output);
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }
    const skipped = try access.skippedAccounts(allocator, passwd_output);
    errdefer {
        for (skipped) |n| allocator.free(n);
        allocator.free(skipped);
    }

    const conn_sudo = access.parseSudoList(sudo_exit, sudo_output);
    var users = try allocator.alloc(RemoteUserInfo, entries.len);
    var built: usize = 0;
    errdefer {
        for (users[0..built]) |*u| u.deinit(allocator);
        allocator.free(users);
    }
    for (entries, 0..) |entry, i| {
        const user_sudo: []const u8 = if (entry.uid == 0)
            access.sudo_yes
        else if (connected_user != null and std.mem.eql(u8, entry.name, connected_user.?))
            conn_sudo
        else
            access.sudo_unknown;
        users[i] = .{
            .name = try allocator.dupe(u8, entry.name),
            .uid = entry.uid,
            .home = try allocator.dupe(u8, entry.home),
            .shell = try allocator.dupe(u8, entry.shell),
            .sudo = user_sudo,
        };
        built += 1;
    }
    return .{
        .users = users,
        .skipped_nologin = skipped,
        .connected_sudo = conn_sudo,
    };
}

/// Evaluates `sshd -T -C` output for an account using `core.sshd_policy`.
pub fn parseSshdPolicy(
    allocator: std.mem.Allocator,
    sshd_t_output: []const u8,
    user: []const u8,
    uid: ?u32,
    home: []const u8,
) !SshdAuditSummary {
    var policy = try sshd_policy.parseEffectiveSshdPolicy(allocator, sshd_t_output, user, uid, home);
    errdefer policy.deinit(allocator);
    const partial = policy.dynamic_sources.len > 0 or policy.warnings.len > 0;
    return .{
        .pubkey_authentication = policy.pubkey_authentication,
        .static_sources = policy.static_sources,
        .dynamic_sources = policy.dynamic_sources,
        .warnings = policy.warnings,
        .forces_partial_coverage = partial,
    };
}

/// Builds a read-only access audit probe command (passwd + sudo -ll + sshd -T).
pub fn buildAccessProbeCommand(allocator: std.mem.Allocator, user: []const u8) ![]u8 {
    if (!access.safeUserName(user)) return error.InvalidUser;
    const q_user = try shellquote.quote(allocator, user);
    defer allocator.free(q_user);
    return std.fmt.allocPrint(
        allocator,
        "printf '%%BEGIN_PASSWD%%\\n'; getent passwd; printf '%%BEGIN_SUDO%%\\n'; LC_ALL=C sudo -n -ll 2>&1 || true; printf '%%BEGIN_SSHD%%\\n'; (sshd -T -C user={s},host=localhost,addr=127.0.0.1 2>/dev/null || sudo -n sshd -T -C user={s},host=localhost,addr=127.0.0.1 2>/dev/null || true)",
        .{ q_user, q_user },
    );
}

/// Builds a reviewed onboarding plan to grant a user SSH access (either
/// standard SSH or `read_only_sftp` forced command).
pub fn buildOnboardPlan(
    allocator: std.mem.Allocator,
    username: []const u8,
    public_key_text: []const u8,
    read_only_sftp: bool,
    forced_sftp_command: []const u8,
    create_user_if_missing: bool,
) !ReviewedAccessPlan {
    if (!access.safeUserName(username)) return error.InvalidUser;
    const normalized = sshkeys.normalizePublicKey(allocator, public_key_text, null) catch return error.InvalidKey;
    defer allocator.free(normalized.line);
    defer allocator.free(normalized.fingerprint_sha256);

    const effective_forced = if (forced_sftp_command.len > 0) forced_sftp_command else "internal-sftp -R";
    if (read_only_sftp and hasControlChars(effective_forced)) return error.InvalidKey;

    const key_line: []u8 = if (read_only_sftp) blk: {
        const opts = try keyjobs.readOnlyRoleOptions(allocator, effective_forced);
        defer allocator.free(opts);
        break :blk try std.fmt.allocPrint(allocator, "{s} {s}", .{ opts, normalized.line });
    } else try allocator.dupe(u8, normalized.line);
    defer allocator.free(key_line);

    const q_user = try shellquote.quote(allocator, username);
    defer allocator.free(q_user);
    const q_key = try shellquote.quote(allocator, key_line);
    defer allocator.free(q_key);

    var commands: std.ArrayList([]u8) = .empty;
    errdefer {
        for (commands.items) |c| allocator.free(c);
        commands.deinit(allocator);
    }
    var effects: std.ArrayList([]u8) = .empty;
    errdefer {
        for (effects.items) |e| allocator.free(e);
        effects.deinit(allocator);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    if (create_user_if_missing) {
        const shell_arg: []const u8 = if (read_only_sftp) "/usr/sbin/nologin" else "/bin/bash";
        try commands.append(allocator, try std.fmt.allocPrint(
            allocator,
            "id -u {s} >/dev/null 2>&1 || useradd -m -s {s} {s}",
            .{ q_user, shell_arg, q_user },
        ));
        try effects.append(allocator, try std.fmt.allocPrint(
            allocator,
            "Create account '{s}' if missing (shell: {s})",
            .{ username, shell_arg },
        ));
    }

    try commands.append(allocator, try std.fmt.allocPrint(
        allocator,
        "home=$(getent passwd {s} | cut -d: -f6) && [ -n \"$home\" ] && install -d -m 700 -o {s} -g {s} \"$home/.ssh\"",
        .{ q_user, q_user, q_user },
    ));
    try commands.append(allocator, try std.fmt.allocPrint(
        allocator,
        "home=$(getent passwd {s} | cut -d: -f6) && ak=\"$home/.ssh/authorized_keys\" && touch \"$ak\" && chmod 600 \"$ak\" && chown {s}:{s} \"$ak\" && grep -qxF {s} \"$ak\" || printf '%s\\n' {s} >> \"$ak\"",
        .{ q_user, q_user, q_user, q_key, q_key },
    ));

    try effects.append(allocator, try std.fmt.allocPrint(
        allocator,
        "Authorize key {s} for '{s}'",
        .{ normalized.fingerprint_sha256, username },
    ));
    if (read_only_sftp) {
        try effects.append(allocator, try std.fmt.allocPrint(
            allocator,
            "Restrict key to read-only SFTP ({s})",
            .{effective_forced},
        ));
    }

    return .{
        .kind = .onboard,
        .summary = try std.fmt.allocPrint(allocator, "Onboard {s} ({s})", .{
            username,
            if (read_only_sftp) "read-only SFTP" else "standard SSH",
        }),
        .target_user = try allocator.dupe(u8, username),
        .commands = try commands.toOwnedSlice(allocator),
        .effects = try effects.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .requires_root = create_user_if_missing,
    };
}

/// Builds a reviewed offboarding plan that removes keys matching
/// `target_fingerprint` from `username`'s authorized_keys (and optionally
/// locks the Unix account).
pub fn buildOffboardPlan(
    allocator: std.mem.Allocator,
    username: []const u8,
    target_fingerprint: []const u8,
    lock_account: bool,
) !ReviewedAccessPlan {
    if (!access.safeUserName(username)) return error.InvalidUser;
    if (!access.validFingerprint(target_fingerprint)) return error.InvalidFingerprint;

    const q_user = try shellquote.quote(allocator, username);
    defer allocator.free(q_user);
    const q_fp = try shellquote.quote(allocator, target_fingerprint);
    defer allocator.free(q_fp);

    var commands: std.ArrayList([]u8) = .empty;
    errdefer {
        for (commands.items) |c| allocator.free(c);
        commands.deinit(allocator);
    }
    var effects: std.ArrayList([]u8) = .empty;
    errdefer {
        for (effects.items) |e| allocator.free(e);
        effects.deinit(allocator);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    // Revoke matching key line using ssh-keygen fingerprint matching into a 0600 temp file.
    try commands.append(allocator, try std.fmt.allocPrint(
        allocator,
        "home=$(getent passwd {s} | cut -d: -f6) && ak=\"$home/.ssh/authorized_keys\" && [ -f \"$ak\" ] && tmp=$(mktemp) && trap 'rm -f \"$tmp\"' EXIT && while IFS= read -r line; do case \"$line\" in ''|'#'*) printf '%s\\n' \"$line\" >> \"$tmp\"; continue;; esac; fp=$(printf '%s\\n' \"$line\" | ssh-keygen -lf - 2>/dev/null | awk '{{print $2}}'); if [ \"$fp\" != {s} ]; then printf '%s\\n' \"$line\" >> \"$tmp\"; fi; done < \"$ak\" && chmod 600 \"$tmp\" && chown {s}:{s} \"$tmp\" && mv -f \"$tmp\" \"$ak\"",
        .{ q_user, q_fp, q_user, q_user },
    ));
    try effects.append(allocator, try std.fmt.allocPrint(
        allocator,
        "Revoke key {s} from {s}'s authorized_keys",
        .{ target_fingerprint, username },
    ));

    if (lock_account) {
        try commands.append(allocator, try std.fmt.allocPrint(
            allocator,
            "usermod -L {s} 2>/dev/null || passwd -l {s}",
            .{ q_user, q_user },
        ));
        try effects.append(allocator, try std.fmt.allocPrint(
            allocator,
            "Lock local account '{s}' against future logins",
            .{username},
        ));
        try warnings.append(allocator, try allocator.dupe(
            u8,
            "Existing active SSH sessions for this user are not automatically terminated.",
        ));
    }

    return .{
        .kind = .offboard,
        .summary = try std.fmt.allocPrint(allocator, "Offboard key {s} from {s}", .{ target_fingerprint, username }),
        .target_user = try allocator.dupe(u8, username),
        .commands = try commands.toOwnedSlice(allocator),
        .effects = try effects.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .requires_root = lock_account,
    };
}

fn validDropInName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    }
    return true;
}

/// Builds a reviewed, fail-closed `sshd_config.d` hardening plan: writes a
/// drop-in config, validates with `sshd -t` BEFORE reload, and removes the
/// drop-in if validation fails so SSH connectivity is never broken.
pub fn buildPolicyHardeningPlan(
    allocator: std.mem.Allocator,
    rules: []const HardeningRule,
    drop_in_name: []const u8,
) !ReviewedAccessPlan {
    if (rules.len == 0) return error.NoHardeningRules;
    if (!validDropInName(drop_in_name)) return error.InvalidDropInName;

    var config_buf: std.ArrayList(u8) = .empty;
    defer config_buf.deinit(allocator);
    try config_buf.appendSlice(allocator, "# Managed by Oars security policy hardening\n");

    var effects: std.ArrayList([]u8) = .empty;
    errdefer {
        for (effects.items) |e| allocator.free(e);
        effects.deinit(allocator);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    var disables_passwords = false;
    for (rules) |rule| {
        try config_buf.appendSlice(allocator, rule.directive());
        try config_buf.append(allocator, '\n');
        try effects.append(allocator, try allocator.dupe(u8, rule.effectSummary()));
        if (rule == .disable_password_auth or rule == .disable_root_login) disables_passwords = true;
    }
    if (disables_passwords) {
        try warnings.append(allocator, try allocator.dupe(
            u8,
            "Verify an authorized SSH key can log in before closing your current session.",
        ));
    }

    const drop_in_path = try std.fmt.allocPrint(allocator, "/etc/ssh/sshd_config.d/{s}.conf", .{drop_in_name});
    defer allocator.free(drop_in_path);
    const q_path = try shellquote.quote(allocator, drop_in_path);
    defer allocator.free(q_path);

    var commands: std.ArrayList([]u8) = .empty;
    errdefer {
        for (commands.items) |c| allocator.free(c);
        commands.deinit(allocator);
    }

    const write_cmd = try buildAtomicWriteCommand(allocator, drop_in_path, config_buf.items, "600", "755");
    try commands.append(allocator, write_cmd);
    try commands.append(allocator, try std.fmt.allocPrint(
        allocator,
        "if ! sshd -t; then rm -f {s}; exit 1; fi",
        .{q_path},
    ));
    try commands.append(allocator, try allocator.dupe(
        u8,
        "systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || service ssh reload 2>/dev/null || service sshd reload",
    ));

    return .{
        .kind = .harden_sshd,
        .summary = try std.fmt.allocPrint(allocator, "Apply {d} sshd hardening rule(s) via {s}", .{ rules.len, drop_in_path }),
        .target_user = try allocator.dupe(u8, "root"),
        .commands = try commands.toOwnedSlice(allocator),
        .effects = try effects.toOwnedSlice(allocator),
        .warnings = try warnings.toOwnedSlice(allocator),
        .requires_root = true,
    };
}

pub fn buildAccessMap(
    allocator: std.mem.Allocator,
    scans: []const *access.Scan,
    identities: []const access.Identity,
) !access.Map {
    return access.buildMap(allocator, scans, identities);
}

pub fn exportAccessCsv(allocator: std.mem.Allocator, map: *const access.Map) ![]u8 {
    return access.exportCsv(allocator, map);
}

pub fn exportAccessJson(allocator: std.mem.Allocator, map: *const access.Map) ![]u8 {
    return access.exportJson(allocator, map);
}

// ============================================================================
// 3. Backups (`backup`)
// ============================================================================

pub const BackupProgress = struct {
    status_text: []u8,
    bytes: u64 = 0,
    total_bytes: u64 = 0,
    percent: u8 = 0,
    speed_bps: u64 = 0,
    eta_sec: i64 = 0,
    transfers: u64 = 0,
    total_transfers: u64 = 0,
    has_error: bool = false,
    last_error: []u8,

    pub fn deinit(self: *BackupProgress, allocator: std.mem.Allocator) void {
        allocator.free(self.status_text);
        allocator.free(self.last_error);
    }
};

pub const BackupCommandPlan = struct {
    action: []const u8,
    command: []u8,
    description: []u8,
    is_destructive: bool = false,

    pub fn deinit(self: *BackupCommandPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
        allocator.free(self.description);
    }
};

pub fn defaultJobsPath(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_dir, "backups.json" });
}

pub fn defaultHistoryPath(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_dir, "backup_runs.jsonl" });
}

pub fn listBackupJobs(
    allocator: std.mem.Allocator,
    io: std.Io,
    jobs_path: []const u8,
    server_id: ?[]const u8,
) ![]backup.Job {
    var store = backup.JobStore{ .allocator = allocator, .path = jobs_path };
    defer store.deinitRecovery();
    if (server_id) |sid| {
        return store.listForServer(io, sid);
    }
    var loaded = try store.loadParsed(io);
    defer loaded.deinit(allocator);
    var out: std.ArrayList(backup.Job) = .empty;
    errdefer {
        for (out.items) |*j| j.deinit(allocator);
        out.deinit(allocator);
    }
    for (loaded.parsed.value.jobs) |j| {
        var copy = backup.Job{
            .id = try backup.dupOrLiteral(allocator, j.id),
            .server_id = try backup.dupOrLiteral(allocator, j.server_id),
            .name = try backup.dupOrLiteral(allocator, j.name),
            .source_path = try backup.dupOrLiteral(allocator, j.source_path),
            .destination = .{
                .type = try backup.dupOrLiteral(allocator, j.destination.type),
                .provider = try backup.dupOrLiteral(allocator, j.destination.provider),
                .bucket = try backup.dupOrLiteral(allocator, j.destination.bucket),
                .prefix = try backup.dupOrLiteral(allocator, j.destination.prefix),
                .endpoint = try backup.dupOrLiteral(allocator, j.destination.endpoint),
                .region = try backup.dupOrLiteral(allocator, j.destination.region),
                .credential_mode = j.destination.credential_mode,
                .storage_class = try backup.dupOrLiteral(allocator, j.destination.storage_class),
            },
            .transfer = j.transfer,
            .schedule = .{
                .mode = try backup.dupOrLiteral(allocator, j.schedule.mode),
                .enabled = j.schedule.enabled,
                .every = j.schedule.every,
                .unit = try backup.dupOrLiteral(allocator, j.schedule.unit),
                .anchor_epoch_sec = j.schedule.anchor_epoch_sec,
                .expr = try backup.dupOrLiteral(allocator, j.schedule.expr),
            },
            .revision = j.revision,
            .created_at_ns = j.created_at_ns,
            .updated_at_ns = j.updated_at_ns,
        };
        errdefer copy.deinit(allocator);
        try out.append(allocator, copy);
    }
    return out.toOwnedSlice(allocator);
}

pub fn saveBackupJob(
    allocator: std.mem.Allocator,
    io: std.Io,
    jobs_path: []const u8,
    input: backup.JobInput,
    expected_revision: ?u64,
    now_ns: i64,
) backup.SaveError!backup.Job {
    var store = backup.JobStore{ .allocator = allocator, .path = jobs_path };
    defer store.deinitRecovery();
    return store.save(io, input, expected_revision, now_ns);
}

pub fn deleteBackupJob(
    allocator: std.mem.Allocator,
    io: std.Io,
    jobs_path: []const u8,
    job_id: []const u8,
    expected_revision: ?u64,
) backup.SaveError!bool {
    var store = backup.JobStore{ .allocator = allocator, .path = jobs_path };
    defer store.deinitRecovery();
    if (expected_revision) |rev| {
        const found = (store.find(io, job_id) catch return error.StoreCorrupt) orelse return false;
        var owned = found;
        defer owned.deinit(allocator);
        if (owned.revision != rev) return error.RevConflict;
    }
    return store.delete(io, job_id);
}

/// Builds a read-only probe command checking rclone installation, version,
/// crontab availability, and Oars backup config presence on the remote server.
pub fn buildRcloneProbeCommand(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(
        u8,
        "printf '%%BEGIN_RCLONE%%\\n'; (command -v rclone && rclone version | head -n 1) || echo MISSING; printf '%%BEGIN_CRON%%\\n'; (crontab -l 2>&1 || true); printf '%%BEGIN_CONF%%\\n'; [ -f " ++ backup.remote_config_shell_word ++ " ] && echo PRESENT || echo ABSENT",
    );
}

/// Shell word for `--config`: an explicit path is quoted literally, while the
/// default resolves under the remote user's home, matching the probe.
fn rcloneConfigWord(allocator: std.mem.Allocator, config_path: ?[]const u8) ![]u8 {
    if (config_path) |path| return shellquote.quote(allocator, path);
    return allocator.dupe(u8, backup.remote_config_shell_word);
}

/// Builds an rclone backup run command (`copy` or `sync`) with JSON stats log
/// output and safe POSIX shell quoting.
pub fn buildRcloneRunCommand(
    allocator: std.mem.Allocator,
    job: *const backup.Job,
    config_path: ?[]const u8,
    dry_run: bool,
) !BackupCommandPlan {
    const remote = try backup.remoteName(allocator, job.id);
    defer allocator.free(remote);
    const dest = try backup.destinationArg(allocator, job, remote);
    defer allocator.free(dest);

    const q_cfg = try rcloneConfigWord(allocator, config_path);
    defer allocator.free(q_cfg);
    const q_src = try shellquote.quote(allocator, job.source_path);
    defer allocator.free(q_src);
    const q_dest = try shellquote.quote(allocator, dest);
    defer allocator.free(q_dest);

    const subcmd = job.transfer.jsonName();
    const dry_flag: []const u8 = if (dry_run) " --dry-run" else "";
    const cmd = try std.fmt.allocPrint(
        allocator,
        "rclone {s} --config {s} --use-json-log --stats 2s --stats-log-level NOTICE{s} {s} {s}",
        .{ subcmd, q_cfg, dry_flag, q_src, q_dest },
    );
    errdefer allocator.free(cmd);
    const desc = try std.fmt.allocPrint(
        allocator,
        "{s}{s} {s} -> {s}",
        .{ if (dry_run) "Dry-run " else "", subcmd, job.source_path, dest },
    );

    return .{
        .action = if (dry_run) "dry_run" else subcmd,
        .command = cmd,
        .description = desc,
        .is_destructive = (job.transfer == .sync and !dry_run),
    };
}

/// Builds a non-destructive `rclone copy` restore command from the backup
/// destination into an explicit absolute `restore_dir`.
pub fn buildRcloneRestoreCommand(
    allocator: std.mem.Allocator,
    job: *const backup.Job,
    restore_dir: []const u8,
    config_path: ?[]const u8,
    dry_run: bool,
) !BackupCommandPlan {
    if (restore_dir.len == 0 or restore_dir[0] != '/' or hasControlChars(restore_dir)) {
        return error.InvalidRestoreDir;
    }
    const remote = try backup.remoteName(allocator, job.id);
    defer allocator.free(remote);
    const dest = try backup.destinationArg(allocator, job, remote);
    defer allocator.free(dest);

    const q_cfg = try rcloneConfigWord(allocator, config_path);
    defer allocator.free(q_cfg);
    const q_src = try shellquote.quote(allocator, dest);
    defer allocator.free(q_src);
    const q_dir = try shellquote.quote(allocator, restore_dir);
    defer allocator.free(q_dir);

    const dry_flag: []const u8 = if (dry_run) " --dry-run" else "";
    const cmd = try std.fmt.allocPrint(
        allocator,
        "mkdir -p {s} && rclone copy --config {s} --use-json-log --stats 2s --stats-log-level NOTICE{s} {s} {s}",
        .{ q_dir, q_cfg, dry_flag, q_src, q_dir },
    );
    errdefer allocator.free(cmd);
    const desc = try std.fmt.allocPrint(
        allocator,
        "{s}Restore {s} -> {s}",
        .{ if (dry_run) "Dry-run " else "", dest, restore_dir },
    );

    return .{
        .action = "restore",
        .command = cmd,
        .description = desc,
        .is_destructive = false,
    };
}

/// Builds a read-only `rclone check` verification command comparing
/// `job.source_path` against the remote backup destination.
pub fn buildRcloneVerifyCommand(
    allocator: std.mem.Allocator,
    job: *const backup.Job,
    config_path: ?[]const u8,
) !BackupCommandPlan {
    const remote = try backup.remoteName(allocator, job.id);
    defer allocator.free(remote);
    const dest = try backup.destinationArg(allocator, job, remote);
    defer allocator.free(dest);

    const q_cfg = try rcloneConfigWord(allocator, config_path);
    defer allocator.free(q_cfg);
    const q_src = try shellquote.quote(allocator, job.source_path);
    defer allocator.free(q_src);
    const q_dest = try shellquote.quote(allocator, dest);
    defer allocator.free(q_dest);

    const cmd = try std.fmt.allocPrint(
        allocator,
        "rclone check --config {s} --use-json-log --stats 2s {s} {s}",
        .{ q_cfg, q_src, q_dest },
    );
    errdefer allocator.free(cmd);
    const desc = try std.fmt.allocPrint(allocator, "Verify {s} against {s}", .{ job.source_path, dest });

    return .{
        .action = "verify",
        .command = cmd,
        .description = desc,
        .is_destructive = false,
    };
}

/// Parses rclone `--use-json-log` output via `core.backup.lastStatsFromLog`
/// into UI-ready transfer counters, percentage, and error summary.
pub fn parseRcloneProgress(allocator: std.mem.Allocator, log_output: []const u8) !BackupProgress {
    const result = backup.lastStatsFromLog(allocator, log_output);
    const stats = result.stats;
    const has_stats = stats.bytes_done > 0 or stats.bytes_total > 0 or stats.files_done > 0 or stats.files_total > 0 or stats.speed_bps > 0;

    const pct: u8 = if (stats.bytes_total > 0) blk: {
        const ratio = (@as(f64, @floatFromInt(stats.bytes_done)) / @as(f64, @floatFromInt(stats.bytes_total))) * 100.0;
        const clamped = @min(@max(ratio, 0.0), 100.0);
        break :blk @intFromFloat(clamped);
    } else if (has_stats and result.@"error".len == 0) 100 else 0;

    const has_error = result.@"error".len > 0;
    const status_text = if (has_error)
        try std.fmt.allocPrint(allocator, "Error: {s}", .{result.@"error"})
    else if (!has_stats)
        try allocator.dupe(u8, "Waiting for rclone stats...")
    else
        try std.fmt.allocPrint(allocator, "{d}% ({d}/{d} files)", .{ pct, stats.files_done, stats.files_total });
    errdefer allocator.free(status_text);

    return .{
        .status_text = status_text,
        .bytes = stats.bytes_done,
        .total_bytes = stats.bytes_total,
        .percent = pct,
        .speed_bps = stats.speed_bps,
        .eta_sec = stats.eta_sec,
        .transfers = stats.files_done,
        .total_transfers = stats.files_total,
        .has_error = has_error,
        .last_error = try allocator.dupe(u8, result.@"error"),
    };
}

// ============================================================================
// 4. Vault (`vault`, `crypto`)
// ============================================================================

/// Owned list of config-only vault sections. Never includes OS keychain
/// credentials, private key files, or raw secret stores.
pub const OwnedSections = struct {
    items: []vault.Section,
    paths: [][]u8,

    pub fn deinit(self: *OwnedSections, allocator: std.mem.Allocator) void {
        for (self.paths) |p| allocator.free(p);
        allocator.free(self.paths);
        allocator.free(self.items);
    }
};

pub const VaultSummary = struct {
    section_count: usize,
    total_records: usize,
    exported_at: i64,
    encrypted: bool = true,
};

pub const VaultImportPreview = struct {
    payload: vault.Payload,
    preview: vault.Preview,

    pub fn deinit(self: *VaultImportPreview, allocator: std.mem.Allocator) void {
        self.preview.deinit(allocator);
        self.payload.deinit(allocator);
    }
};

/// Returns the standard configuration-only vault sections inside `data_dir`.
/// OS keychain secrets and private SSH keys are strictly excluded.
pub fn defaultConfigSections(allocator: std.mem.Allocator, data_dir: []const u8) !OwnedSections {
    const specs = [_]struct { name: []const u8, file: []const u8 }{
        .{ .name = "servers", .file = "servers.json" },
        .{ .name = "access_identities", .file = access.identity_store_name },
        .{ .name = "backup_jobs", .file = "backups.json" },
        .{ .name = "logs", .file = "logs.json" },
        .{ .name = "scripts", .file = "scripts.json" },
        .{ .name = "apps", .file = "apps.json" },
    };

    var items = try allocator.alloc(vault.Section, specs.len);
    errdefer allocator.free(items);
    var paths = try allocator.alloc([]u8, specs.len);
    var built: usize = 0;
    errdefer {
        for (paths[0..built]) |p| allocator.free(p);
        allocator.free(paths);
    }
    for (specs, 0..) |spec, i| {
        const joined = try std.fs.path.join(allocator, &.{ data_dir, spec.file });
        paths[i] = joined;
        items[i] = .{ .name = spec.name, .path = joined, .jsonl = false };
        built += 1;
    }
    return .{ .items = items, .paths = paths };
}

/// Exports the specified configuration sections into a password-protected
/// AES-256-GCM + PBKDF2-HMAC-SHA256 `.oarsvault` file. Plaintext is zeroed
/// immediately after encryption.
pub fn exportEncryptedVault(
    io: std.Io,
    allocator: std.mem.Allocator,
    sections: []const vault.Section,
    dest_path: []const u8,
    password: []const u8,
) vault.PayloadError!VaultSummary {
    if (password.len < vault.min_password_len) return error.PasswordTooShort;

    var payload = try vault.buildPayload(io, allocator, sections);
    defer payload.deinit(allocator);

    var total_records: usize = 0;
    var it = payload.sections.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .array) {
            total_records += entry.value_ptr.array.items.len;
        } else if (entry.value_ptr.* == .object) {
            total_records += 1;
        }
    }

    const serialized = vault.serializePayload(allocator, &payload) catch return error.OutOfMemory;
    defer {
        std.crypto.secureZero(u8, serialized);
        allocator.free(serialized);
    }

    try vault.writeVaultFile(io, allocator, dest_path, password, serialized);
    return .{
        .section_count = payload.sections.count(),
        .total_records = total_records,
        .exported_at = payload.exported_at,
        .encrypted = true,
    };
}

/// Authenticates, decrypts, parses, and dry-run previews an encrypted
/// `.oarsvault` file against local config sections without writing anything.
pub fn previewEncryptedVaultImport(
    io: std.Io,
    allocator: std.mem.Allocator,
    vault_path: []const u8,
    password: []const u8,
    sections: []const vault.Section,
) vault.PayloadError!VaultImportPreview {
    const plaintext = try vault.readVaultFile(io, allocator, vault_path, password);
    defer {
        std.crypto.secureZero(u8, plaintext);
        allocator.free(plaintext);
    }

    var payload = try vault.parsePayload(allocator, plaintext);
    errdefer payload.deinit(allocator);

    var preview = try vault.previewImport(io, allocator, &payload, sections);
    errdefer preview.deinit(allocator);

    return .{
        .payload = payload,
        .preview = preview,
    };
}

/// Applies a previously previewed vault import with explicit conflict choices.
pub fn applyVaultImport(
    io: std.Io,
    allocator: std.mem.Allocator,
    import_preview: *const VaultImportPreview,
    sections: []const vault.Section,
    options: vault.ImportOptions,
) vault.PayloadError!vault.ImportResult {
    return vault.applyImport(io, allocator, &import_preview.payload, sections, options);
}

/// Checks whether `password` authenticates `vault_path` without exposing data.
pub fn verifyVaultPassword(
    io: std.Io,
    allocator: std.mem.Allocator,
    vault_path: []const u8,
    password: []const u8,
) bool {
    const plaintext = vault.readVaultFile(io, allocator, vault_path, password) catch return false;
    std.crypto.secureZero(u8, plaintext);
    allocator.free(plaintext);
    return true;
}

// ============================================================================
// 5. Updates (`updates`)
// ============================================================================

pub const UpdateCheckResult = struct {
    current_version: []const u8,
    latest_version: []u8,
    update_available: bool,
    comparison: std.math.Order,
    status_json: []u8,

    pub fn deinit(self: *UpdateCheckResult, allocator: std.mem.Allocator) void {
        allocator.free(self.latest_version);
        allocator.free(self.status_json);
    }
};

pub fn currentVersion() []const u8 {
    return updates.version;
}

pub fn compareVersions(candidate: []const u8, current: []const u8) !std.math.Order {
    return updates.compareVersions(candidate, current);
}

pub fn isNewerVersion(candidate: []const u8, current: []const u8) !bool {
    return updates.newer(candidate, current);
}

/// Validates and checks a strict `schema_version: 1` release feed JSON payload
/// against `current_override` (or `core.updates.version` when null).
pub fn checkReleaseFeed(
    allocator: std.mem.Allocator,
    feed_json: []const u8,
    current_override: ?[]const u8,
) !UpdateCheckResult {
    const cur = current_override orelse updates.version;
    var latest_buf: [64]u8 = undefined;
    const is_newer = try updates.parseFeed(allocator, feed_json, cur, &latest_buf);
    const latest_slice = std.mem.sliceTo(&latest_buf, 0);
    const order = try updates.compareVersions(latest_slice, cur);

    const status = updates.UpdateStatus{
        .mode = .manual,
        .state = if (is_newer) .available else .idle,
        .can_check = true,
        .latest_version = latest_slice,
    };
    const status_json = try formatUpdateStatusJson(allocator, status, false);
    errdefer allocator.free(status_json);

    return .{
        .current_version = cur,
        .latest_version = try allocator.dupe(u8, latest_slice),
        .update_available = is_newer,
        .comparison = order,
        .status_json = status_json,
    };
}

pub fn formatUpdateStatusJson(
    allocator: std.mem.Allocator,
    status: updates.UpdateStatus,
    busy: bool,
) ![]u8 {
    var buf: [8192]u8 = undefined;
    const formatted = try updates.writeStatusFrom(&buf, status, busy);
    return allocator.dupe(u8, formatted);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const test_ed25519_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBs5Tnge2MIGi6Zcyo04aosYAQ+iwk4hKYUNpIHkyMQt alice@laptop";
const test_ed25519_fp = "SHA256:IIiiMx8dWbmaEVhH8Oc9GEt16E2UPRuGtQ3itmbNZxs";
const test_rsa_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCxmO6ejIfO+XeLfYjN9QM/sSlagHECPodVIdSm8Qq76UKWvspCEINF5+1gJkU42np3igApZXmU9+sK4ycRnHv12JwELlpwS+gr08Uv13dv+XYdrvXxSyLqAM2DplOysn9jUtfmcEN98/KGAnQpdDoq+EUu4Bvxuo/BLBr0GVsjG+x43HI916EjDqX56f5L/ooTVSYJDHfBC1kgG/m6OFQ5SrcSyudLqpx+0Q86BaAxqQuDQMJxsBpdeFuiK8Km4dUTcXajyBmXNqtH+OfX8VBUPwwilPKHmPmpHU51VWFmW6ZXRz/kdk6VBm0dgEjSRJeMV0/3n3XEqvwQHBO3R6U7 bob@workstation";
const test_rsa_fp = "SHA256:el3RAdX7MPz8bGotR4kPQ4XBQTl42+OD1WbuC4jrRtg";

test "ops_security SSH keys: parse, add, revoke, rotate, and conflict guard" {
    const allocator = testing.allocator;
    const initial = "# managed keys\nrestrict,command=\"internal-sftp -R\" " ++ test_ed25519_key ++ "\nnot-a-valid-key\n";

    var view = try parseAuthorizedKeys(allocator, "/home/alice/.ssh/authorized_keys", initial);
    defer view.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), view.valid_count);
    try testing.expectEqual(@as(usize, 1), view.malformed_count);
    try testing.expectEqualStrings(test_ed25519_fp, view.keys[0].fingerprint_sha256);
    try testing.expectEqualStrings("role_forced", view.keys[0].policy_level);
    try testing.expect(!view.keys[1].parsed);

    // Duplicate add is rejected.
    try testing.expectError(
        error.DuplicateKey,
        buildAddKeyPlan(allocator, view.source_path, initial, test_ed25519_key, null, null),
    );

    // Add a new RSA key cleanly.
    var add_plan = try buildAddKeyPlan(allocator, view.source_path, initial, test_rsa_key, "bob@new", "no-port-forwarding");
    defer add_plan.deinit(allocator);
    try testing.expectEqual(KeyMutationAction.add, add_plan.action);
    try testing.expectEqualStrings(test_rsa_fp, add_plan.fingerprint_sha256);
    try testing.expect(std.mem.indexOf(u8, add_plan.updated_content, "no-port-forwarding ssh-rsa ") != null);
    try testing.expect(std.mem.indexOf(u8, add_plan.updated_content, "bob@new") != null);
    try testing.expect(std.mem.indexOf(u8, add_plan.command, "base64 -d") != null);

    // Rotate the first key while preserving its restrict,command="..." options.
    var rotate_plan = try buildRotateKeyPlan(
        allocator,
        view.source_path,
        initial,
        view.file_sha256,
        test_ed25519_fp,
        view.keys[0].line_hash,
        test_rsa_key,
        "rotated-key",
        true,
    );
    defer rotate_plan.deinit(allocator);
    try testing.expectEqual(KeyMutationAction.rotate, rotate_plan.action);
    try testing.expect(std.mem.indexOf(u8, rotate_plan.updated_content, "restrict,command=\"internal-sftp -R\" ssh-rsa ") != null);
    try testing.expect(std.mem.indexOf(u8, rotate_plan.updated_content, "not-a-valid-key") != null);

    // Conflict guard rejects stale file hash.
    try testing.expectError(
        error.Conflict,
        buildRevokeKeyPlan(allocator, view.source_path, initial, "stale-hash", test_ed25519_fp, view.keys[0].line_hash),
    );

    // Revoke with matching guards succeeds and keeps comments/other lines.
    var revoke_plan = try buildRevokeKeyPlan(
        allocator,
        view.source_path,
        initial,
        view.file_sha256,
        test_ed25519_fp,
        view.keys[0].line_hash,
    );
    defer revoke_plan.deinit(allocator);
    try testing.expect(std.mem.indexOf(u8, revoke_plan.updated_content, test_ed25519_key) == null);
    try testing.expect(std.mem.indexOf(u8, revoke_plan.updated_content, "# managed keys") != null);

    const read_cmd = try buildReadAuthorizedKeysCommand(allocator, "/home/alice/.ssh/authorized_keys");
    defer allocator.free(read_cmd);
    try testing.expect(std.mem.indexOf(u8, read_cmd, "'/home/alice/.ssh/authorized_keys'") != null);
}

test "ops_security SSH key job status snapshot and progress line" {
    const allocator = testing.allocator;
    const steps = try allocator.alloc(keyjobs.Step, 3);
    steps[0] = .{ .id = "check_source", .state = .done };
    steps[1] = .{ .id = "write", .state = .running };
    steps[2] = .{ .id = "verify", .state = .queued };
    const job = try allocator.create(keyjobs.Job);
    job.* = .{
        .id = try allocator.dupe(u8, "job-1"),
        .operation_id = try allocator.dupe(u8, "op-1"),
        .server_id = try allocator.dupe(u8, "srv-1"),
        .kind = .add,
        .account_name = null,
        .source_path = try allocator.dupe(u8, "/root/.ssh/authorized_keys"),
        .file_sha256 = try allocator.dupe(u8, ""),
        .payload = .{ .add = .{
            .normalized_line = try allocator.dupe(u8, test_ed25519_key),
            .fingerprint = try allocator.dupe(u8, test_ed25519_fp),
        } },
        .created_at_ns = 100,
        .state = .running,
        .steps = steps,
        .touched_ns = 100,
    };
    defer job.deinit(allocator);

    var snap = try createKeyJobStatus(allocator, job);
    defer snap.deinit(allocator);
    try testing.expectEqualStrings("job-1", snap.id);
    try testing.expectEqualStrings("sshkeys.add", snap.kind);
    try testing.expectEqualStrings("running", snap.state);
    try testing.expectEqual(@as(usize, 1), snap.completed_steps);
    try testing.expectEqual(@as(usize, 3), snap.total_steps);

    var line_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("sshkeys.add: running (1/3)", buildKeyJobProgressLine(job, &line_buf));
}

test "ops_security access management: users, sshd policy, onboard, offboard, hardening" {
    const allocator = testing.allocator;
    const passwd =
        \\root:x:0:0:root:/root:/bin/bash
        \\daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
        \\deploy:x:1000:1000:Deploy:/home/deploy:/bin/bash
        \\
    ;
    var report = try parseRemoteUsers(allocator, passwd, "deploy", 0, "User deploy may run:\n (ALL : ALL) NOPASSWD: ALL\n");
    defer report.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), report.users.len);
    try testing.expectEqual(@as(usize, 1), report.skipped_nologin.len);
    try testing.expectEqualStrings("full", report.connected_sudo);
    try testing.expectEqualStrings("full", report.users[0].sudo);
    try testing.expectEqualStrings("full", report.users[1].sudo);

    var policy = try parseSshdPolicy(
        allocator,
        "pubkeyauthentication yes\nauthorizedkeysfile .ssh/authorized_keys\nauthorizedkeyscommand /usr/local/bin/keys %u\n",
        "deploy",
        1000,
        "/home/deploy",
    );
    defer policy.deinit(allocator);
    try testing.expectEqual(true, policy.pubkey_authentication.?);
    try testing.expect(policy.forces_partial_coverage);
    try testing.expectEqual(@as(usize, 1), policy.static_sources.len);

    const probe = try buildAccessProbeCommand(allocator, "deploy");
    defer allocator.free(probe);
    try testing.expect(std.mem.indexOf(u8, probe, "getent passwd") != null);
    try testing.expect(std.mem.indexOf(u8, probe, "sshd -T -C") != null);

    var onboard = try buildOnboardPlan(allocator, "reports", test_ed25519_key, true, "internal-sftp -R", true);
    defer onboard.deinit(allocator);
    try testing.expectEqual(AccessPlanKind.onboard, onboard.kind);
    try testing.expect(onboard.requires_root);
    try testing.expectEqual(@as(usize, 3), onboard.commands.len);
    try testing.expect(std.mem.indexOf(u8, onboard.commands[2], "restrict,command=\"internal-sftp -R\"") != null);

    var offboard = try buildOffboardPlan(allocator, "deploy", test_ed25519_fp, true);
    defer offboard.deinit(allocator);
    try testing.expectEqual(AccessPlanKind.offboard, offboard.kind);
    try testing.expectEqual(@as(usize, 2), offboard.commands.len);
    try testing.expect(offboard.warnings.len > 0);

    var harden = try buildPolicyHardeningPlan(
        allocator,
        &.{ .disable_password_auth, .disable_root_password, .set_max_auth_tries },
        "99-oars-hardening",
    );
    defer harden.deinit(allocator);
    try testing.expectEqual(AccessPlanKind.harden_sshd, harden.kind);
    try testing.expectEqual(@as(usize, 3), harden.commands.len);
    try testing.expect(std.mem.indexOf(u8, harden.commands[1], "sshd -t") != null);
    try testing.expectError(error.InvalidDropInName, buildPolicyHardeningPlan(allocator, &.{.disable_password_auth}, "../bad"));
    try testing.expectError(error.NoHardeningRules, buildPolicyHardeningPlan(allocator, &.{}, "99-empty"));
}

test "ops_security backups: store CRUD, rclone commands, and progress parsing" {
    const allocator = testing.allocator;
    const io = testing.io;

    const probe = try buildRcloneProbeCommand(allocator);
    defer allocator.free(probe);
    try testing.expect(std.mem.indexOf(u8, probe, "rclone version") != null);

    if (builtin.os.tag != .windows) {
        var dir_buf: [128]u8 = undefined;
        const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/oars-ops-sec-bk-{d}", .{std.Io.Timestamp.now(io, .real).nanoseconds});
        defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        const jobs_path = try defaultJobsPath(allocator, dir);
        defer allocator.free(jobs_path);

        var saved = try saveBackupJob(allocator, io, jobs_path, .{
            .server_id = "srv-1",
            .name = "nightly-db",
            .source_path = "/var/backups/pg",
            .destination = .{
                .provider = "aws",
                .bucket = "acme-backups",
                .prefix = "prod/pg",
                .region = "us-east-1",
            },
            .transfer = "copy",
        }, null, 1_000);
        defer saved.deinit(allocator);

        const jobs = try listBackupJobs(allocator, io, jobs_path, "srv-1");
        defer {
            for (jobs) |*j| j.deinit(allocator);
            allocator.free(jobs);
        }
        try testing.expectEqual(@as(usize, 1), jobs.len);
        try testing.expectEqualStrings("nightly-db", jobs[0].name);

        const all_jobs = try listBackupJobs(allocator, io, jobs_path, null);
        defer {
            for (all_jobs) |*j| j.deinit(allocator);
            allocator.free(all_jobs);
        }
        try testing.expectEqual(@as(usize, 1), all_jobs.len);

        var run_plan = try buildRcloneRunCommand(allocator, &saved, null, false);
        defer run_plan.deinit(allocator);
        try testing.expect(!run_plan.is_destructive);
        try testing.expect(std.mem.indexOf(u8, run_plan.command, "rclone copy ") != null);
        try testing.expect(std.mem.indexOf(u8, run_plan.command, "--use-json-log") != null);

        var restore_plan = try buildRcloneRestoreCommand(allocator, &saved, "/tmp/restore-test", null, true);
        defer restore_plan.deinit(allocator);
        try testing.expect(std.mem.indexOf(u8, restore_plan.command, "--dry-run") != null);
        try testing.expectError(error.InvalidRestoreDir, buildRcloneRestoreCommand(allocator, &saved, "relative/dir", null, false));

        var verify_plan = try buildRcloneVerifyCommand(allocator, &saved, null);
        defer verify_plan.deinit(allocator);
        try testing.expect(std.mem.indexOf(u8, verify_plan.command, "rclone check ") != null);

        try testing.expect(try deleteBackupJob(allocator, io, jobs_path, saved.id, saved.revision));
    }

    const rclone_log =
        \\{"level":"notice","msg":"stats","stats":{"bytes":512,"totalBytes":1024,"speed":256.5,"eta":2,"transfers":1,"totalTransfers":2,"errors":0}}
        \\
    ;
    var prog = try parseRcloneProgress(allocator, rclone_log);
    defer prog.deinit(allocator);
    try testing.expectEqual(@as(u8, 50), prog.percent);
    try testing.expectEqual(@as(u64, 512), prog.bytes);
    try testing.expectEqual(@as(u64, 1024), prog.total_bytes);
    try testing.expectEqual(@as(u64, 1), prog.transfers);
    try testing.expectEqual(@as(u64, 2), prog.total_transfers);
    try testing.expectEqualStrings("50% (1/2 files)", prog.status_text);
}

test "ops_security backups: run, restore, and verify use the probed rclone config" {
    const allocator = testing.allocator;
    const config_arg = "--config \"$HOME/.config/oars/rclone.conf\" ";
    const job = backup.Job{
        .id = "bk-1",
        .server_id = "srv-1",
        .name = "nightly",
        .source_path = "/srv/$HOME/it's data",
        .destination = .{ .bucket = "acme", .prefix = "prod" },
    };

    const probe = try buildRcloneProbeCommand(allocator);
    defer allocator.free(probe);
    try testing.expect(std.mem.indexOf(u8, probe, "[ -f \"$HOME/.config/oars/rclone.conf\" ]") != null);

    var run = try buildRcloneRunCommand(allocator, &job, null, false);
    defer run.deinit(allocator);
    var restore = try buildRcloneRestoreCommand(allocator, &job, "/tmp/$HOME/it's restored", null, false);
    defer restore.deinit(allocator);
    var verify = try buildRcloneVerifyCommand(allocator, &job, null);
    defer verify.deinit(allocator);

    const quoted_source = "'/srv/$HOME/it'\\''s data'";
    const quoted_restore = "'/tmp/$HOME/it'\\''s restored'";
    try testing.expect(std.mem.indexOf(u8, run.command, quoted_source) != null);
    try testing.expect(std.mem.indexOf(u8, verify.command, quoted_source) != null);
    try testing.expect(std.mem.startsWith(u8, restore.command, "mkdir -p " ++ quoted_restore ++ " && "));
    try testing.expect(std.mem.endsWith(u8, restore.command, " " ++ quoted_restore));

    for ([_][]const u8{ run.command, restore.command, verify.command }) |command| {
        try testing.expect(std.mem.indexOf(u8, command, config_arg) != null);
        try testing.expect(std.mem.indexOf(u8, command, "~") == null);
        if (builtin.os.tag == .windows) continue;

        // Let a real shell expand the command against stubs: the config must
        // arrive as one argument under $HOME, even when HOME has a space.
        const script = try std.fmt.allocPrint(
            allocator,
            "HOME='/tmp/oars home'; mkdir() {{ :; }}; rclone() {{ printf '<%s>\\n' \"$@\"; }}; {s}",
            .{command},
        );
        defer allocator.free(script);
        const result = try std.process.run(allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", script } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expect(std.mem.indexOf(u8, result.stdout, "<--config>\n</tmp/oars home/.config/oars/rclone.conf>\n") != null);
    }

    // An explicit config path is caller data and stays literal.
    var explicit = try buildRcloneRunCommand(allocator, &job, "/etc/$HOME/rclone.conf", false);
    defer explicit.deinit(allocator);
    try testing.expect(std.mem.indexOf(u8, explicit.command, "--config '/etc/$HOME/rclone.conf' ") != null);
}

test "ops_security vault: encrypted export, password verify, preview, and import" {
    if (builtin.os.tag == .windows) return;
    const allocator = testing.allocator;
    const io = testing.io;
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var src_dir_buf: [128]u8 = undefined;
    var dst_dir_buf: [128]u8 = undefined;
    const src_dir = try std.fmt.bufPrint(&src_dir_buf, "/tmp/oars-vault-src-{d}", .{now});
    const dst_dir = try std.fmt.bufPrint(&dst_dir_buf, "/tmp/oars-vault-dst-{d}", .{now});
    defer std.Io.Dir.cwd().deleteTree(io, src_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dst_dir) catch {};

    try std.Io.Dir.cwd().createDirPath(io, src_dir);
    try std.Io.Dir.cwd().createDirPath(io, dst_dir);

    const src_servers = try std.fs.path.join(allocator, &.{ src_dir, "servers.json" });
    defer allocator.free(src_servers);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = src_servers,
        .data = "[{\"id\":\"s1\",\"host\":\"10.0.0.1\",\"port\":22,\"user\":\"root\",\"auth_method\":\"key\"}]",
    });

    var src_sections = try defaultConfigSections(allocator, src_dir);
    defer src_sections.deinit(allocator);
    var dst_sections = try defaultConfigSections(allocator, dst_dir);
    defer dst_sections.deinit(allocator);

    const vault_path = try std.fs.path.join(allocator, &.{ dst_dir, "backup.oarsvault" });
    defer allocator.free(vault_path);

    // Short password rejected.
    try testing.expectError(
        error.PasswordTooShort,
        exportEncryptedVault(io, allocator, src_sections.items, vault_path, "too-short"),
    );

    const summary = try exportEncryptedVault(io, allocator, src_sections.items, vault_path, "correct horse battery staple");
    try testing.expect(summary.encrypted);
    try testing.expectEqual(@as(usize, 6), summary.section_count);
    try testing.expectEqual(@as(usize, 1), summary.total_records);

    try testing.expect(verifyVaultPassword(io, allocator, vault_path, "correct horse battery staple"));
    try testing.expect(!verifyVaultPassword(io, allocator, vault_path, "wrong horse battery staple"));

    var preview = try previewEncryptedVaultImport(io, allocator, vault_path, "correct horse battery staple", dst_sections.items);
    defer preview.deinit(allocator);
    var saw_new_server = false;
    for (preview.preview.reports.items) |*r| {
        if (std.mem.eql(u8, r.name, "servers")) {
            try testing.expectEqual(@as(usize, 1), r.new);
            saw_new_server = true;
        }
    }
    try testing.expect(saw_new_server);

    var applied = try applyVaultImport(io, allocator, &preview, dst_sections.items, .{});
    defer applied.deinit(allocator);
    try testing.expect(applied.notes.items.len >= 1);
}

test "ops_security updates: version comparison and release feed check" {
    const allocator = testing.allocator;
    try testing.expectEqualStrings(updates.version, currentVersion());
    try testing.expect(try isNewerVersion("0.2.0", "0.1.0"));
    try testing.expect(!try isNewerVersion("0.1.0", "0.1.0"));
    try testing.expectEqual(std.math.Order.lt, try compareVersions("0.1.0", "1.0.0"));

    var avail = try checkReleaseFeed(allocator, "{\"schema_version\":1,\"version\":\"0.3.1\"}", "0.1.0");
    defer avail.deinit(allocator);
    try testing.expect(avail.update_available);
    try testing.expectEqualStrings("0.3.1", avail.latest_version);
    try testing.expectEqual(std.math.Order.gt, avail.comparison);
    try testing.expect(std.mem.indexOf(u8, avail.status_json, "\"state\":\"available\"") != null);

    var current = try checkReleaseFeed(allocator, "{\"schema_version\":1,\"version\":\"0.1.0\"}", "0.1.0");
    defer current.deinit(allocator);
    try testing.expect(!current.update_available);
    try testing.expectEqual(std.math.Order.eq, current.comparison);
    try testing.expect(std.mem.indexOf(u8, current.status_json, "\"state\":\"idle\"") != null);
}
