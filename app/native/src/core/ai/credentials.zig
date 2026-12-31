//! Runtime-thread credential facade and OS-keychain / Native SDK boundary.
//!
//! Decoupled from WebView `build_options` and C `oars_ai_secure_entry`:
//! `app/native/` injects secrets retrieved via Native SDK's OS `credentials`
//! effect (Keychain / Secret Service / Credential Manager / Keystore) using a
//! custom `Service` callback or the bounded, `secureZero`-wiped `MemoryStore`.
//! Secrets are never serialized into `ai.json` or `exa.json`.

const std = @import("std");

pub const service_name = "dev.oars.ai";
pub const exa_account = "exa:api_key";
pub const max_secret_bytes: usize = 4096;
pub const max_account_bytes: usize = 256;
pub const max_prompt_title_bytes: usize = 128;
pub const max_prompt_message_bytes: usize = 1024;
pub const max_memory_entries: usize = 32;

pub const ConfigureStatus = enum { configured, canceled, denied, unavailable };
pub const Status = enum { configured, missing, denied, unavailable };

pub const Error = error{
    NotInstalled,
    WrongThread,
    InvalidProviderId,
    InvalidAccount,
    InvalidPromptText,
    InvalidSecret,
    SecretTooLarge,
    CredentialMissing,
    Denied,
    Unavailable,
};

pub const ServiceError = error{ Denied, Unavailable };

pub const Service = struct {
    context: *anyopaque,
    set_fn: *const fn (context: *anyopaque, service: []const u8, account: []const u8, secret: []const u8) ServiceError!void,
    get_fn: *const fn (context: *anyopaque, service: []const u8, account: []const u8, output: []u8) ServiceError!?usize,
    delete_fn: *const fn (context: *anyopaque, service: []const u8, account: []const u8) ServiceError!bool,

    fn set(self: Service, account: []const u8, secret: []const u8) ServiceError!void {
        return self.set_fn(self.context, service_name, account, secret);
    }

    fn get(self: Service, account: []const u8, output: []u8) ServiceError!?usize {
        return self.get_fn(self.context, service_name, account, output);
    }

    fn delete(self: Service, account: []const u8) ServiceError!bool {
        return self.delete_fn(self.context, service_name, account);
    }
};

pub const PromptResult = struct {
    status: ConfigureStatus,
    len: usize = 0,
};

pub const Prompt = struct {
    context: ?*anyopaque = null,
    invoke_fn: *const fn (context: ?*anyopaque, title: []const u8, message: []const u8, output: []u8) PromptResult,

    pub fn invoke(self: Prompt, title: []const u8, message: []const u8, output: []u8) PromptResult {
        return self.invoke_fn(self.context, title, message, output);
    }

    /// Fallback prompt when no interactive modal secure-entry dialog is wired.
    pub fn unavailable() Prompt {
        return .{ .invoke_fn = unavailablePrompt };
    }

    /// Alias kept for API symmetry with WebView callers; returns `.unavailable`
    /// unless a platform prompt callback is supplied.
    pub fn native() Prompt {
        return unavailable();
    }
};

fn unavailablePrompt(_: ?*anyopaque, _: []const u8, _: []const u8, _: []u8) PromptResult {
    return .{ .status = .unavailable };
}

pub const SecretBuffer = struct {
    bytes: [max_secret_bytes]u8 = [_]u8{0} ** max_secret_bytes,
    len: usize = 0,

    pub fn fromSlice(value: []const u8) Error!SecretBuffer {
        if (value.len > max_secret_bytes) return error.SecretTooLarge;
        if (!validSecret(value)) return error.InvalidSecret;
        var buf = SecretBuffer{};
        @memcpy(buf.bytes[0..value.len], value);
        buf.len = value.len;
        return buf;
    }

    pub fn slice(self: *const SecretBuffer) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn clear(self: *SecretBuffer) void {
        std.crypto.secureZero(u8, &self.bytes);
        self.len = 0;
    }
};

/// Bounded, thread-safe in-memory credential cache backing `Service`.
/// `app/native/` populates this when Native SDK's asynchronous OS `credentials`
/// effect resolves, and wipes every byte via `std.crypto.secureZero` on delete,
/// overwrite, or shutdown.
pub const MemoryStore = struct {
    const Entry = struct {
        in_use: bool = false,
        account_buf: [max_account_bytes]u8 = [_]u8{0} ** max_account_bytes,
        account_len: usize = 0,
        secret: SecretBuffer = .{},

        fn account(self: *const Entry) []const u8 {
            return self.account_buf[0..self.account_len];
        }

        fn wipe(self: *Entry) void {
            self.secret.clear();
            std.crypto.secureZero(u8, &self.account_buf);
            self.account_len = 0;
            self.in_use = false;
        }
    };

    mutex: std.atomic.Mutex = .unlocked,
    entries: [max_memory_entries]Entry = [_]Entry{.{}} ** max_memory_entries,

    pub fn deinit(self: *MemoryStore) void {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (&self.entries) |*entry| entry.wipe();
    }

    pub fn service(self: *MemoryStore) Service {
        return .{
            .context = self,
            .set_fn = setFn,
            .get_fn = getFn,
            .delete_fn = deleteFn,
        };
    }

    fn setFn(context: *anyopaque, _: []const u8, account: []const u8, secret: []const u8) ServiceError!void {
        const self: *MemoryStore = @ptrCast(@alignCast(context));
        if (account.len == 0 or account.len > max_account_bytes or secret.len == 0 or secret.len > max_secret_bytes) return error.Unavailable;
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        var free_slot: ?usize = null;
        for (&self.entries, 0..) |*entry, index| {
            if (entry.in_use and std.mem.eql(u8, entry.account(), account)) {
                entry.secret.clear();
                @memcpy(entry.secret.bytes[0..secret.len], secret);
                entry.secret.len = secret.len;
                return;
            }
            if (!entry.in_use and free_slot == null) free_slot = index;
        }
        const slot = free_slot orelse return error.Unavailable;
        var entry = &self.entries[slot];
        @memcpy(entry.account_buf[0..account.len], account);
        entry.account_len = account.len;
        entry.secret.clear();
        @memcpy(entry.secret.bytes[0..secret.len], secret);
        entry.secret.len = secret.len;
        entry.in_use = true;
    }

    fn getFn(context: *anyopaque, _: []const u8, account: []const u8, output: []u8) ServiceError!?usize {
        const self: *MemoryStore = @ptrCast(@alignCast(context));
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (&self.entries) |*entry| {
            if (!entry.in_use or !std.mem.eql(u8, entry.account(), account)) continue;
            if (entry.secret.len > output.len) return error.Unavailable;
            @memcpy(output[0..entry.secret.len], entry.secret.slice());
            return entry.secret.len;
        }
        return null;
    }

    fn deleteFn(context: *anyopaque, _: []const u8, account: []const u8) ServiceError!bool {
        const self: *MemoryStore = @ptrCast(@alignCast(context));
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (&self.entries) |*entry| {
            if (!entry.in_use or !std.mem.eql(u8, entry.account(), account)) continue;
            entry.wipe();
            return true;
        }
        return false;
    }
};

/// Installed by the UI/runtime thread and cleared on shutdown. A provider or
/// Exa worker thread receives only a stack-owned `SecretBuffer` and can never
/// call this facade directly.
pub const Facade = struct {
    service: ?Service = null,
    runtime_thread: ?std.Thread.Id = null,
    accepting: bool = false,

    pub fn install(self: *Facade, service: Service) void {
        self.service = service;
        self.runtime_thread = std.Thread.getCurrentId();
        self.accepting = true;
    }

    pub fn clear(self: *Facade) void {
        self.accepting = false;
        self.service = null;
        self.runtime_thread = null;
    }

    fn resolve(self: *Facade) Error!Service {
        if (!self.accepting) return error.NotInstalled;
        const expected = self.runtime_thread orelse return error.NotInstalled;
        if (std.Thread.getCurrentId() != expected) return error.WrongThread;
        return self.service orelse error.NotInstalled;
    }

    pub fn configure(self: *Facade, prompt: Prompt, provider_id: []const u8, title: []const u8, message: []const u8) Error!ConfigureStatus {
        var account_buffer: [max_account_bytes]u8 = undefined;
        const account = try accountForProvider(provider_id, &account_buffer);
        return self.configureNamed(prompt, account, title, message);
    }

    pub fn configureNamed(self: *Facade, prompt: Prompt, account: []const u8, title: []const u8, message: []const u8) Error!ConfigureStatus {
        const service = try self.resolve();
        if (!validAccount(account)) return error.InvalidAccount;
        if (!validPromptText(title, max_prompt_title_bytes) or !validPromptText(message, max_prompt_message_bytes)) return error.InvalidPromptText;

        var secret = SecretBuffer{};
        defer secret.clear();
        const prompted = prompt.invoke(title, message, &secret.bytes);
        switch (prompted.status) {
            .canceled, .denied, .unavailable => return prompted.status,
            .configured => {},
        }
        if (prompted.len > secret.bytes.len) return error.SecretTooLarge;
        secret.len = prompted.len;
        if (!validSecret(secret.slice())) return error.InvalidSecret;
        service.set(account, secret.slice()) catch |err| return switch (err) {
            error.Denied => .denied,
            error.Unavailable => .unavailable,
        };
        return .configured;
    }

    /// Directly stores a secret obtained from Native SDK's OS `credentials`
    /// effect for a provider account.
    pub fn setProviderSecret(self: *Facade, provider_id: []const u8, secret_value: []const u8) Error!ConfigureStatus {
        var account_buffer: [max_account_bytes]u8 = undefined;
        const account = try accountForProvider(provider_id, &account_buffer);
        return self.setNamed(account, secret_value);
    }

    /// Directly stores a secret obtained from Native SDK's OS `credentials`
    /// effect for a named account (e.g. `exa_account`).
    pub fn setNamed(self: *Facade, account: []const u8, secret_value: []const u8) Error!ConfigureStatus {
        const service = try self.resolve();
        if (!validAccount(account)) return error.InvalidAccount;
        if (secret_value.len > max_secret_bytes) return error.SecretTooLarge;
        if (!validSecret(secret_value)) return error.InvalidSecret;
        service.set(account, secret_value) catch |err| return switch (err) {
            error.Denied => .denied,
            error.Unavailable => .unavailable,
        };
        return .configured;
    }

    pub fn status(self: *Facade, provider_id: []const u8) Error!Status {
        var account_buffer: [max_account_bytes]u8 = undefined;
        const account = try accountForProvider(provider_id, &account_buffer);
        return self.statusNamed(account);
    }

    pub fn statusNamed(self: *Facade, account: []const u8) Error!Status {
        const service = try self.resolve();
        if (!validAccount(account)) return error.InvalidAccount;
        var secret = SecretBuffer{};
        defer secret.clear();
        const len = service.get(account, &secret.bytes) catch |err| return switch (err) {
            error.Denied => .denied,
            error.Unavailable => .unavailable,
        };
        if (len) |value| {
            if (value == 0 or value > secret.bytes.len) return error.InvalidSecret;
            secret.len = value;
            return if (validSecret(secret.slice())) .configured else error.InvalidSecret;
        }
        return .missing;
    }

    pub fn delete(self: *Facade, provider_id: []const u8) Error!Status {
        var account_buffer: [max_account_bytes]u8 = undefined;
        const account = try accountForProvider(provider_id, &account_buffer);
        return self.deleteNamed(account);
    }

    pub fn deleteNamed(self: *Facade, account: []const u8) Error!Status {
        const service = try self.resolve();
        if (!validAccount(account)) return error.InvalidAccount;
        _ = service.delete(account) catch |err| return switch (err) {
            error.Denied => .denied,
            error.Unavailable => .unavailable,
        };
        return .missing;
    }

    /// Copies one provider credential on the runtime thread for a worker job.
    /// The caller owns and must clear the returned buffer on every exit path.
    pub fn copySecret(self: *Facade, provider_id: []const u8) Error!SecretBuffer {
        var account_buffer: [max_account_bytes]u8 = undefined;
        const account = try accountForProvider(provider_id, &account_buffer);
        return self.copySecretNamed(account);
    }

    /// Copies one named credential (such as `exa_account`) on the runtime thread.
    pub fn copySecretNamed(self: *Facade, account: []const u8) Error!SecretBuffer {
        const service = try self.resolve();
        if (!validAccount(account)) return error.InvalidAccount;
        var secret = SecretBuffer{};
        errdefer secret.clear();
        const maybe_len = service.get(account, &secret.bytes) catch |err| return switch (err) {
            error.Denied => error.Denied,
            error.Unavailable => error.Unavailable,
        };
        const len = maybe_len orelse return error.CredentialMissing;
        if (len == 0 or len > secret.bytes.len) return error.InvalidSecret;
        secret.len = len;
        if (!validSecret(secret.slice())) return error.InvalidSecret;
        return secret;
    }
};

pub fn accountForProvider(provider_id: []const u8, output: []u8) Error![]const u8 {
    if (provider_id.len < 4 or provider_id.len > 64 or !std.mem.startsWith(u8, provider_id, "aip-")) return error.InvalidProviderId;
    for (provider_id[4..]) |ch| switch (ch) {
        'a'...'f', '0'...'9' => {},
        else => return error.InvalidProviderId,
    };
    return std.fmt.bufPrint(output, "ai:{s}", .{provider_id}) catch error.InvalidProviderId;
}

fn validAccount(value: []const u8) bool {
    if (value.len == 0 or value.len > max_account_bytes) return false;
    for (value) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', ':', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

fn validPromptText(value: []const u8, max: usize) bool {
    return value.len > 0 and value.len <= max and std.unicode.utf8ValidateSlice(value) and std.mem.indexOfScalar(u8, value, 0) == null;
}

fn validSecret(value: []const u8) bool {
    return value.len > 0 and value.len <= max_secret_bytes and std.unicode.utf8ValidateSlice(value) and std.mem.indexOfScalar(u8, value, 0) == null;
}

fn lockSpin(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

const Fake = struct {
    secret: [max_secret_bytes]u8 = [_]u8{0} ** max_secret_bytes,
    len: usize = 0,
    prompt_value: []const u8 = "sk-test-canary",
    prompt_status: ConfigureStatus = .configured,
    service_error: ?ServiceError = null,
    set_count: usize = 0,
    delete_count: usize = 0,

    fn set(context: *anyopaque, _: []const u8, _: []const u8, secret: []const u8) ServiceError!void {
        const self: *Fake = @ptrCast(@alignCast(context));
        if (self.service_error) |err| return err;
        @memcpy(self.secret[0..secret.len], secret);
        self.len = secret.len;
        self.set_count += 1;
    }

    fn get(context: *anyopaque, _: []const u8, _: []const u8, output: []u8) ServiceError!?usize {
        const self: *Fake = @ptrCast(@alignCast(context));
        if (self.service_error) |err| return err;
        if (self.len == 0) return null;
        @memcpy(output[0..self.len], self.secret[0..self.len]);
        return self.len;
    }

    fn delete(context: *anyopaque, _: []const u8, _: []const u8) ServiceError!bool {
        const self: *Fake = @ptrCast(@alignCast(context));
        if (self.service_error) |err| return err;
        const existed = self.len > 0;
        std.crypto.secureZero(u8, &self.secret);
        self.len = 0;
        self.delete_count += 1;
        return existed;
    }

    fn prompt(context: ?*anyopaque, _: []const u8, _: []const u8, output: []u8) PromptResult {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        if (self.prompt_status != .configured) return .{ .status = self.prompt_status };
        if (self.prompt_value.len > output.len) return .{ .status = .configured, .len = output.len + 1 };
        @memcpy(output[0..self.prompt_value.len], self.prompt_value);
        return .{ .status = .configured, .len = self.prompt_value.len };
    }

    fn service(self: *Fake) Service {
        return .{ .context = self, .set_fn = set, .get_fn = get, .delete_fn = delete };
    }

    fn promptAdapter(self: *Fake) Prompt {
        return .{ .context = self, .invoke_fn = prompt };
    }
};

test "credential facade configures replaces reports and deletes without exposing a value" {
    var fake = Fake{};
    var facade = Facade{};
    facade.install(fake.service());
    defer facade.clear();
    const provider_id = "aip-0123456789abcdef0123456789abcdef";
    try std.testing.expectEqual(.missing, try facade.status(provider_id));
    try std.testing.expectEqual(.configured, try facade.configure(fake.promptAdapter(), provider_id, "Provider key", "OpenAI at https://api.openai.com"));
    try std.testing.expectEqual(@as(usize, 1), fake.set_count);
    try std.testing.expectEqual(.configured, try facade.status(provider_id));
    fake.prompt_value = "sk-replacement";
    try std.testing.expectEqual(.configured, try facade.configure(fake.promptAdapter(), provider_id, "Provider key", "Replace key"));
    try std.testing.expectEqualStrings("sk-replacement", fake.secret[0..fake.len]);
    var copied = try facade.copySecret(provider_id);
    try std.testing.expectEqualStrings("sk-replacement", copied.slice());
    copied.clear();
    try std.testing.expectEqual(.missing, try facade.delete(provider_id));
    try std.testing.expectEqual(.missing, try facade.status(provider_id));
}

test "memory store supports provider and named Exa credentials and wipes on deinit" {
    var memory = MemoryStore{};
    defer memory.deinit();
    var facade = Facade{};
    facade.install(memory.service());
    defer facade.clear();

    const provider_id = "aip-0123456789abcdef0123456789abcdef";
    try std.testing.expectEqual(.configured, try facade.setProviderSecret(provider_id, "sk-provider-1"));
    try std.testing.expectEqual(.configured, try facade.setNamed(exa_account, "exa-secret-1"));
    try std.testing.expectEqual(.configured, try facade.status(provider_id));
    try std.testing.expectEqual(.configured, try facade.statusNamed(exa_account));

    var prov_secret = try facade.copySecret(provider_id);
    defer prov_secret.clear();
    try std.testing.expectEqualStrings("sk-provider-1", prov_secret.slice());

    var exa_secret = try facade.copySecretNamed(exa_account);
    defer exa_secret.clear();
    try std.testing.expectEqualStrings("exa-secret-1", exa_secret.slice());

    try std.testing.expectEqual(.missing, try facade.deleteNamed(exa_account));
    try std.testing.expectError(error.CredentialMissing, facade.copySecretNamed(exa_account));
}

test "credential facade has explicit cancel denied unavailable and bounds" {
    const provider_id = "aip-0123456789abcdef0123456789abcdef";
    var fake = Fake{};
    var facade = Facade{};
    facade.install(fake.service());
    defer facade.clear();
    fake.prompt_status = .canceled;
    try std.testing.expectEqual(.canceled, try facade.configure(fake.promptAdapter(), provider_id, "Provider key", "Canceled"));
    fake.prompt_status = .denied;
    try std.testing.expectEqual(.denied, try facade.configure(fake.promptAdapter(), provider_id, "Provider key", "Denied"));
    fake.prompt_status = .unavailable;
    try std.testing.expectEqual(.unavailable, try facade.configure(fake.promptAdapter(), provider_id, "Provider key", "Unavailable"));
    fake.prompt_status = .configured;
    var oversized: [max_secret_bytes + 1]u8 = [_]u8{'x'} ** (max_secret_bytes + 1);
    fake.prompt_value = &oversized;
    try std.testing.expectError(error.SecretTooLarge, facade.configure(fake.promptAdapter(), provider_id, "Provider key", "Too large"));
    fake.service_error = error.Denied;
    try std.testing.expectEqual(.denied, try facade.status(provider_id));
    fake.service_error = error.Unavailable;
    try std.testing.expectEqual(.unavailable, try facade.status(provider_id));
}

test "secret buffer clear overwrites full capacity" {
    var secret = SecretBuffer{};
    @memset(&secret.bytes, 0xa5);
    secret.len = secret.bytes.len;
    secret.clear();
    try std.testing.expectEqual(@as(usize, 0), secret.len);
    for (secret.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

fn wrongThreadStatus(facade: *Facade, result: *?Error) void {
    _ = facade.status("aip-0123456789abcdef0123456789abcdef") catch |err| {
        result.* = err;
        return;
    };
}

test "credential facade rejects another thread and use after stop" {
    var fake = Fake{};
    var facade = Facade{};
    facade.install(fake.service());
    var result: ?Error = null;
    const thread = try std.Thread.spawn(.{}, wrongThreadStatus, .{ &facade, &result });
    thread.join();
    try std.testing.expectEqual(error.WrongThread, result.?);
    facade.clear();
    try std.testing.expectError(error.NotInstalled, facade.status("aip-0123456789abcdef0123456789abcdef"));
}
