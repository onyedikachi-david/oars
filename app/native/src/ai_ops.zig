//! Native app AI + Exa operations facade (`app/native/src/ai_ops.zig`).
//!
//! Wraps `oars_core.ai` for `app/native/`:
//! - Provider config (`ai.json`) & Exa config (`exa.json`) persistence
//! - Credential injection from Native SDK OS `credentials` effects
//! - Reviewed context assembly (server snapshot + bounded `<= 16 KiB` Exa web excerpts)
//! - Chat transcript & disclosure-gate tracking
//! - Async streaming turns (coordinator worker threads) and sync worker-thread turns
//! - `FrozenProposal` verification (`command_sha256` + `proposal.isDestructive`)
//! - Phase 2 operator-reviewed Exa tool proposals (`search_web_docs` / `fetch_web_page`)

const std = @import("std");
const core = @import("oars_core");
pub const ai = core.ai;

pub const Error = error{
    NotStarted,
    DisclosureRequired,
    ExaDisabled,
    ExaCredentialNotBound,
    ExaBusy,
    ExaTurnBudgetExceeded,
    AttachmentLimitExceeded,
    ProposalNotFound,
    InvalidProposalState,
    HashMismatch,
    DestructiveAcknowledgementRequired,
    OutOfMemory,
};

pub const TranscriptRole = enum {
    user,
    assistant,
    proposal,
    question,
    web_tool,
    system_notice,
};

pub const TranscriptEntry = struct {
    id: []u8,
    role: TranscriptRole,
    text: []u8,
    command: ?[]u8 = null,
    command_sha256: ?[]u8 = null,
    destructive: bool = false,
    needs_sudo: bool = false,
    timestamp_ms: i64 = 0,

    pub fn deinit(self: *TranscriptEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.text);
        if (self.command) |c| allocator.free(c);
        if (self.command_sha256) |h| allocator.free(h);
    }
};

pub const WebToolProposalState = enum {
    awaiting_approval,
    approved,
    running,
    completed,
    canceled,
    failed,
};

/// Phase 2 operator-reviewed Exa tool proposal (`search_web_docs` or `fetch_web_page`).
pub const WebToolProposal = struct {
    id: []u8,
    turn_id: []u8,
    provider_call_id: []u8,
    kind: ai.tool_call.ToolKind,
    query: ?[]u8 = null,
    objective: []u8,
    include_domains: [][]u8 = &.{},
    urls: [][]u8 = &.{},
    max_age_hours: ?i32 = null,
    leak_report: ai.exa.LeakReport,
    state: WebToolProposalState = .awaiting_approval,
    result_context_text: ?[]u8 = null,
    cost_dollars: ?f64 = null,
    error_message: ?[]u8 = null,

    pub fn deinit(self: *WebToolProposal, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.turn_id);
        allocator.free(self.provider_call_id);
        if (self.query) |q| allocator.free(q);
        allocator.free(self.objective);
        for (self.include_domains) |d| allocator.free(d);
        if (self.include_domains.len > 0) allocator.free(self.include_domains);
        for (self.urls) |u| allocator.free(u);
        if (self.urls.len > 0) allocator.free(self.urls);
        self.leak_report.deinit(allocator);
        if (self.result_context_text) |t| allocator.free(t);
        if (self.error_message) |e| allocator.free(e);
    }
};

pub const ExaWorkerOutcome = struct {
    done: bool = false,
    ok: bool = false,
    error_text: []u8 = &.{},
    search_response: ?ai.exa.SearchResponse = null,
    contents_response: ?ai.exa.ContentsResponse = null,

    pub fn deinit(self: *ExaWorkerOutcome, allocator: std.mem.Allocator) void {
        if (self.error_text.len > 0) allocator.free(self.error_text);
        if (self.search_response) |*r| r.deinit(allocator);
        if (self.contents_response) |*r| r.deinit(allocator);
        self.* = .{};
    }
};

/// Main AI + Exa workspace controller owned by `app/native/`.
pub const Workspace = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider_path: []u8,
    exa_config_path: []u8,
    journal_path: []u8,
    subsystem: ai.Subsystem,
    exa_http: ai.exa.HttpTransport = ai.exa.HttpTransport.native(),

    // Operator-reviewed disclosure and UI state
    selected_provider_id: ?[]u8 = null,
    active_thread_id: ?[]u8 = null,
    disclosure_accepted: bool = false,
    attached_web_excerpts: std.ArrayList(ai.exa.WebExcerpt) = .empty,
    attached_web_notices: std.ArrayList([]u8) = .empty,
    transcript: std.ArrayList(TranscriptEntry) = .empty,
    web_tool_proposals: std.ArrayList(WebToolProposal) = .empty,
    exa_calls_in_current_turn: usize = 0,
    next_local_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8) !*Workspace {
        const self = try allocator.create(Workspace);
        errdefer allocator.destroy(self);

        const provider_path = try std.fmt.allocPrint(allocator, "{s}/ai.json", .{data_dir});
        errdefer allocator.free(provider_path);
        const exa_config_path = try std.fmt.allocPrint(allocator, "{s}/exa.json", .{data_dir});
        errdefer allocator.free(exa_config_path);
        const journal_path = try std.fmt.allocPrint(allocator, "{s}/ai_journal.jsonl", .{data_dir});
        errdefer allocator.free(journal_path);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .provider_path = provider_path,
            .exa_config_path = exa_config_path,
            .journal_path = journal_path,
            .subsystem = ai.Subsystem.init(allocator, provider_path, exa_config_path, journal_path),
        };
        self.subsystem.installMemoryCredentials();
        return self;
    }

    pub fn start(self: *Workspace, enable_exa_tools: bool) void {
        self.subsystem.startWorkers(self.io, enable_exa_tools);
        if (self.subsystem.turns) |*turns| {
            turns.recover(nowMs(self.io)) catch {};
        }
    }

    pub fn deinit(self: *Workspace) void {
        self.subsystem.deinit();
        if (self.selected_provider_id) |id| self.allocator.free(id);
        if (self.active_thread_id) |id| self.allocator.free(id);
        for (self.attached_web_excerpts.items) |*e| e.deinit(self.allocator);
        self.attached_web_excerpts.deinit(self.allocator);
        for (self.attached_web_notices.items) |n| self.allocator.free(n);
        self.attached_web_notices.deinit(self.allocator);
        for (self.transcript.items) |*t| t.deinit(self.allocator);
        self.transcript.deinit(self.allocator);
        for (self.web_tool_proposals.items) |*p| p.deinit(self.allocator);
        self.web_tool_proposals.deinit(self.allocator);
        self.allocator.free(self.provider_path);
        self.allocator.free(self.exa_config_path);
        self.allocator.free(self.journal_path);
        self.allocator.destroy(self);
    }

    // --- Provider management (`ai.json`) -----------------------------------

    pub fn listProviders(self: *Workspace) ![]ai.provider.Public {
        return self.subsystem.providers.list(self.io);
    }

    pub fn getProvider(self: *Workspace, provider_id: []const u8) !ai.provider.Public {
        return self.subsystem.providers.get(self.io, provider_id);
    }

    pub fn saveProvider(self: *Workspace, operation_id: []const u8, draft: ai.provider.Draft, expected_revision: ?u64) !ai.provider.Public {
        const saved = try self.subsystem.providers.save(self.io, operation_id, draft, expected_revision);
        self.disclosure_accepted = false;
        return saved;
    }

    pub fn deleteProvider(self: *Workspace, operation_id: []const u8, provider_id: []const u8, expected_revision: u64) !void {
        try self.subsystem.providers.delete(self.io, operation_id, provider_id, expected_revision);
        _ = self.subsystem.credential_facade.delete(provider_id) catch {};
        if (self.selected_provider_id) |selected| {
            if (std.mem.eql(u8, selected, provider_id)) {
                self.allocator.free(selected);
                self.selected_provider_id = null;
                self.disclosure_accepted = false;
            }
        }
    }

    pub fn selectProvider(self: *Workspace, provider_id: []const u8) !void {
        const copy = try self.allocator.dupe(u8, provider_id);
        if (self.selected_provider_id) |old| self.allocator.free(old);
        self.selected_provider_id = copy;
        self.disclosure_accepted = false;
    }

    /// Injects a provider API key retrieved via Native SDK OS `credentials`
    /// effect and binds it to the provider's exact normalized `base_url`.
    pub fn injectProviderSecret(self: *Workspace, provider_id: []const u8, secret_value: []const u8) !void {
        var current = try self.subsystem.providers.get(self.io, provider_id);
        defer current.deinit(self.allocator);
        const status = try self.subsystem.credential_facade.setProviderSecret(provider_id, secret_value);
        if (status != .configured) return error.NotStarted;
        try self.subsystem.providers.bindCredential(self.io, provider_id, current.base_url);
    }

    pub fn deleteProviderSecret(self: *Workspace, provider_id: []const u8) !void {
        _ = try self.subsystem.credential_facade.delete(provider_id);
        try self.subsystem.providers.unbindCredential(self.io, provider_id);
    }

    pub fn providerCredentialStatus(self: *Workspace, provider_id: []const u8) !ai.credentials.Status {
        return self.subsystem.credential_facade.status(provider_id);
    }

    pub fn startProviderTest(self: *Workspace, operation_id: []const u8, provider_id: []const u8) !ai.provider_test.State {
        const tests = &(self.subsystem.provider_tests orelse return error.NotStarted);
        try tests.checkCapacity();
        var selected = try self.subsystem.providers.get(self.io, provider_id);
        errdefer selected.deinit(self.allocator);
        const generation = (try self.subsystem.providers.credentialGeneration(self.io, provider_id, selected.base_url)) orelse return error.NotStarted;
        var secret = try self.subsystem.credential_facade.copySecret(provider_id);
        errdefer secret.clear();
        return tests.admitOwned(operation_id, selected, generation, secret);
    }

    pub fn pollProviderTest(self: *Workspace, operation_id: []const u8, cursor: u64, rewind: bool) !struct { poll: ai.events.Poll, state: ai.provider_test.State } {
        const tests = &(self.subsystem.provider_tests orelse return error.NotStarted);
        const r = try tests.poll(operation_id, cursor, rewind);
        return .{ .poll = r.poll, .state = r.state };
    }

    pub fn cancelProviderTest(self: *Workspace, operation_id: []const u8) !ai.provider_test.State {
        const tests = &(self.subsystem.provider_tests orelse return error.NotStarted);
        return tests.cancel(operation_id);
    }

    // --- Exa config & retrieval (`exa.json`) -------------------------------

    pub fn loadExaConfig(self: *Workspace) !ai.exa.ExaConfig {
        return self.subsystem.exa_config.load(self.io);
    }

    pub fn saveExaConfig(self: *Workspace, draft: ai.exa.ConfigDraft) !ai.exa.ExaConfig {
        var prev = self.subsystem.exa_config.load(self.io) catch ai.exa.ExaConfig{};
        defer prev.deinit(self.allocator);
        const saved = try self.subsystem.exa_config.save(self.io, draft);
        if (prev.region != saved.region) {
            self.subsystem.exa_cache.clear();
        }
        return saved;
    }

    /// Injects `EXA_API_KEY` obtained via Native SDK OS `credentials` effect
    /// and binds it to the current Exa region origin (`api.exa.ai` or `api.eu.exa.ai`).
    pub fn injectExaSecret(self: *Workspace, secret_value: []const u8) !ai.exa.ExaConfig {
        const status = try self.subsystem.credential_facade.setNamed(ai.credentials.exa_account, secret_value);
        if (status != .configured) return error.NotStarted;
        self.subsystem.exa_cache.clear();
        return self.subsystem.exa_config.bindCredential(self.io);
    }

    pub fn deleteExaSecret(self: *Workspace) !ai.exa.ExaConfig {
        _ = try self.subsystem.credential_facade.deleteNamed(ai.credentials.exa_account);
        self.subsystem.exa_cache.clear();
        return self.subsystem.exa_config.unbindCredential(self.io);
    }

    pub fn exaCredentialStatus(self: *Workspace) !ai.credentials.Status {
        return self.subsystem.credential_facade.statusNamed(ai.credentials.exa_account);
    }

    pub fn copyExaSecret(self: *Workspace) !ai.credentials.SecretBuffer {
        return self.subsystem.credential_facade.copySecretNamed(ai.credentials.exa_account);
    }

    pub fn scanExaQuery(self: *Workspace, query: []const u8, active_hostname: ?[]const u8, active_host: ?[]const u8) !ai.exa.LeakReport {
        return ai.exa.scanQueryForLeaks(self.allocator, query, active_hostname, active_host);
    }

    pub fn redactExaQuery(self: *Workspace, query: []const u8, active_hostname: ?[]const u8, active_host: ?[]const u8) ![]u8 {
        return ai.exa.redactQueryLeaks(self.allocator, query, active_hostname, active_host);
    }

    pub fn testExaConnection(self: *Workspace, cancellation: *ai.transport.Cancellation) !ai.exa.TestResult {
        var secret = try self.copyExaSecret();
        defer secret.clear();
        return self.testExaConnectionWithSecret(&secret, cancellation);
    }

    pub fn testExaConnectionWithSecret(self: *Workspace, secret: *const ai.credentials.SecretBuffer, cancellation: *ai.transport.Cancellation) !ai.exa.TestResult {
        var cfg = try self.subsystem.exa_config.load(self.io);
        defer cfg.deinit(self.allocator);
        if (!cfg.isCredentialBound()) return error.ExaCredentialNotBound;
        if (!self.subsystem.exa_limiter.tryAcquire()) return error.ExaBusy;
        defer self.subsystem.exa_limiter.release();

        const res = ai.exa.testConnection(self.allocator, self.io, cfg.region, secret, cancellation, self.exa_http) catch |err| {
            var failed_cfg = self.subsystem.exa_config.recordTestResult(self.io, cfg.region, cfg.revision, cfg.credential_generation, .failed, nowMs(self.io)) catch null;
            if (failed_cfg) |*c| c.deinit(self.allocator);
            return err;
        };
        var passed_cfg = self.subsystem.exa_config.recordTestResult(self.io, cfg.region, cfg.revision, cfg.credential_generation, .passed, nowMs(self.io)) catch null;
        if (passed_cfg) |*c| c.deinit(self.allocator);
        return res;
    }

    pub fn searchWeb(self: *Workspace, req: ai.exa.SearchRequest, cancellation: *ai.transport.Cancellation) !ai.exa.SearchResponse {
        var secret = try self.copyExaSecret();
        defer secret.clear();
        return self.searchWebWithSecret(&secret, req, cancellation);
    }

    pub fn searchWebWithSecret(self: *Workspace, secret: *const ai.credentials.SecretBuffer, req: ai.exa.SearchRequest, cancellation: *ai.transport.Cancellation) !ai.exa.SearchResponse {
        var cfg = try self.subsystem.exa_config.load(self.io);
        defer cfg.deinit(self.allocator);
        if (!cfg.enabled) return error.ExaDisabled;
        if (!cfg.isCredentialBound()) return error.ExaCredentialNotBound;

        const now = nowMs(self.io);
        const bypass_cache = req.max_age_hours != null and req.max_age_hours.? == 0;
        var cache_key: ?[]u8 = null;
        defer if (cache_key) |k| self.allocator.free(k);
        if (!bypass_cache) {
            cache_key = try std.fmt.allocPrint(self.allocator, "{s}:{s}:{d}:{s}", .{ cfg.region.jsonName(), req.search_type.jsonName(), req.num_results, req.query });
            if (self.subsystem.exa_cache.get(cache_key.?, now)) |hit| return hit;
        }

        if (!self.subsystem.exa_limiter.tryAcquire()) return error.ExaBusy;
        defer self.subsystem.exa_limiter.release();

        var effective = req;
        if (effective.include_domains.len == 0 and cfg.default_domains.len > 0) {
            effective.include_domains = cfg.default_domains;
        }

        const resp = try ai.exa.search(self.allocator, self.io, cfg.region, secret, effective, cancellation, self.exa_http);
        if (cache_key) |k| {
            self.subsystem.exa_cache.put(k, &resp, now) catch {};
        }
        return resp;
    }

    pub fn fetchWebUrls(self: *Workspace, req: ai.exa.ContentsRequest, cancellation: *ai.transport.Cancellation) !ai.exa.ContentsResponse {
        var secret = try self.copyExaSecret();
        defer secret.clear();
        return self.fetchWebUrlsWithSecret(&secret, req, cancellation);
    }

    pub fn fetchWebUrlsWithSecret(self: *Workspace, secret: *const ai.credentials.SecretBuffer, req: ai.exa.ContentsRequest, cancellation: *ai.transport.Cancellation) !ai.exa.ContentsResponse {
        var cfg = try self.subsystem.exa_config.load(self.io);
        defer cfg.deinit(self.allocator);
        if (!cfg.enabled) return error.ExaDisabled;
        if (!cfg.isCredentialBound()) return error.ExaCredentialNotBound;
        if (!self.subsystem.exa_limiter.tryAcquire()) return error.ExaBusy;
        defer self.subsystem.exa_limiter.release();

        return ai.exa.fetchContents(self.allocator, self.io, cfg.region, secret, req, cancellation, self.exa_http);
    }

    // --- Reviewed context & web excerpt attachment -------------------------

    pub fn attachWebExcerpt(self: *Workspace, excerpt: ai.exa.WebExcerpt) !void {
        if (self.attached_web_excerpts.items.len >= ai.types.max_exa_attached_sources) return error.AttachmentLimitExceeded;
        const cloned = try excerpt.clone(self.allocator);
        try self.attached_web_excerpts.append(self.allocator, cloned);
        self.disclosure_accepted = false;
    }

    pub fn removeWebExcerpt(self: *Workspace, index: usize) void {
        if (index >= self.attached_web_excerpts.items.len) return;
        var removed = self.attached_web_excerpts.orderedRemove(index);
        removed.deinit(self.allocator);
        self.disclosure_accepted = false;
    }

    pub fn clearWebExcerpts(self: *Workspace) void {
        for (self.attached_web_excerpts.items) |*e| e.deinit(self.allocator);
        self.attached_web_excerpts.clearRetainingCapacity();
        for (self.attached_web_notices.items) |n| self.allocator.free(n);
        self.attached_web_notices.clearRetainingCapacity();
        self.disclosure_accepted = false;
    }

    pub fn setDisclosureAccepted(self: *Workspace, accepted: bool) void {
        self.disclosure_accepted = accepted;
    }

    /// Assembles reviewed server context + attached Exa excerpts into bounded
    /// JSON (`web_sources` capped at `<= 16 KiB`) + SHA-256 `context_hash`.
    pub fn assembleReviewedContext(self: *Workspace, base_snapshot: ai.context.ServerContextSnapshot) !ai.context.SerializedContext {
        const ref_count = self.attached_web_excerpts.items.len;
        const refs = try self.allocator.alloc(ai.context.WebExcerptRef, ref_count);
        defer self.allocator.free(refs);
        for (self.attached_web_excerpts.items, 0..) |item, i| {
            refs[i] = .{
                .url = item.url,
                .title = item.title,
                .published_date = item.published_date,
                .source_kind = if (item.source_kind == .search_highlight) .search_highlight else .fetched_page,
                .freshness = item.source_freshness,
                .excerpt = item.excerpt,
            };
        }

        const notices = try self.allocator.alloc([]const u8, self.attached_web_notices.items.len);
        defer self.allocator.free(notices);
        for (self.attached_web_notices.items, 0..) |n, i| notices[i] = n;

        var combined = base_snapshot;
        combined.web_excerpts = refs;
        combined.web_notices = notices;
        return ai.context.serializeContextSnapshot(self.allocator, combined);
    }

    // --- Streaming & sync turn execution -----------------------------------

    pub fn appendTranscript(self: *Workspace, role: TranscriptRole, text: []const u8, command: ?[]const u8, command_sha256: ?[]const u8, destructive: bool, needs_sudo: bool) !void {
        const id = try std.fmt.allocPrint(self.allocator, "msg-{d}", .{self.next_local_id});
        errdefer self.allocator.free(id);
        self.next_local_id += 1;
        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);
        const cmd_copy = if (command) |c| try self.allocator.dupe(u8, c) else null;
        errdefer if (cmd_copy) |c| self.allocator.free(c);
        const hash_copy = if (command_sha256) |h| try self.allocator.dupe(u8, h) else null;
        try self.transcript.append(self.allocator, .{
            .id = id,
            .role = role,
            .text = text_copy,
            .command = cmd_copy,
            .command_sha256 = hash_copy,
            .destructive = destructive,
            .needs_sudo = needs_sudo,
            .timestamp_ms = nowMs(self.io),
        });
    }

    /// Starts an asynchronous streaming turn on a coordinator worker thread.
    /// Requires `disclosure_accepted == true`.
    pub fn startTurn(
        self: *Workspace,
        operation_id: []const u8,
        provider_id: []const u8,
        connection_id: u64,
        message: []const u8,
        server_snapshot: ai.context.ServerContextSnapshot,
    ) !ai.coordinator.Admission {
        if (!self.disclosure_accepted) return error.DisclosureRequired;
        const turns = &(self.subsystem.turns orelse return error.NotStarted);

        var selected = try self.subsystem.providers.get(self.io, provider_id);
        errdefer selected.deinit(self.allocator);
        const generation = (try self.subsystem.providers.credentialGeneration(self.io, provider_id, selected.base_url)) orelse return error.NotStarted;
        var secret = try self.subsystem.credential_facade.copySecret(provider_id);
        errdefer secret.clear();

        var ctx = try self.assembleReviewedContext(server_snapshot);
        defer ctx.deinit(self.allocator);

        const admission = try turns.admitOwned(
            operation_id,
            self.active_thread_id,
            server_snapshot.server_id,
            selected,
            generation,
            connection_id,
            message,
            ctx.context_json,
            nowMs(self.io),
        );
        try turns.setSecretAndStart(admission.turn_id, secret);
        self.exa_calls_in_current_turn = 0;

        if (self.active_thread_id == null) {
            self.active_thread_id = try self.allocator.dupe(u8, admission.thread_id);
        }
        try self.appendTranscript(.user, message, null, null, false, false);
        return admission;
    }

    pub fn pollTurn(self: *Workspace, turn_id: []const u8, cursor: u64, rewind: bool) !struct { poll: ai.events.Poll, state: ai.types.TurnState } {
        const turns = &(self.subsystem.turns orelse return error.NotStarted);
        const r = try turns.poll(turn_id, cursor, rewind);
        return .{ .poll = r.poll, .state = r.state };
    }

    pub fn cancelTurn(self: *Workspace, turn_id: []const u8) !ai.types.TurnState {
        const turns = &(self.subsystem.turns orelse return error.NotStarted);
        return turns.cancel(turn_id, nowMs(self.io));
    }

    /// Synchronous single-shot provider turn helper for worker-thread `Fx` jobs.
    pub fn executeTurnSync(
        self: *Workspace,
        client_request_id: []const u8,
        provider_id: []const u8,
        message: []const u8,
        server_snapshot: ai.context.ServerContextSnapshot,
        continuation_json: []const u8,
        enable_exa_tools: bool,
        cancellation: *ai.transport.Cancellation,
    ) !ai.coordinator.RunOutput {
        if (!self.disclosure_accepted) return error.DisclosureRequired;
        var selected = try self.subsystem.providers.get(self.io, provider_id);
        defer selected.deinit(self.allocator);
        var secret = try self.subsystem.credential_facade.copySecret(provider_id);
        defer secret.clear();
        var ctx = try self.assembleReviewedContext(server_snapshot);
        defer ctx.deinit(self.allocator);

        const runner = if (enable_exa_tools) ai.coordinator.Runner.nativeWithExaTools() else ai.coordinator.Runner.native();
        return runner.run_fn(
            runner.context,
            self.allocator,
            self.io,
            &selected,
            &secret,
            client_request_id,
            message,
            ctx.context_json,
            continuation_json,
            null,
            cancellation,
            .{},
        );
    }

    // --- FrozenProposal verification (`command_sha256` + `isDestructive`) --

    pub fn verifyProposalCommand(command: []const u8, expected_sha256: []const u8) bool {
        if (expected_sha256.len != 64) return false;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(command, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        return std.mem.eql(u8, &hex, expected_sha256);
    }

    pub fn isDestructiveCommand(command: []const u8) bool {
        return ai.proposal.isDestructive(command);
    }

    pub fn editCommandProposal(
        self: *Workspace,
        operation_id: []const u8,
        proposal_id: []const u8,
        expected_revision: u64,
        new_command: []const u8,
    ) !ai.coordinator.FrozenProposal {
        const turns = &(self.subsystem.turns orelse return error.NotStarted);
        return turns.editProposal(operation_id, proposal_id, expected_revision, new_command, nowMs(self.io));
    }

    pub fn approveCommandProposal(
        self: *Workspace,
        operation_id: []const u8,
        proposal_id: []const u8,
        expected_revision: u64,
        expected_command_sha256: []const u8,
        destructive_warning_ack: bool,
        current_connection_id: u64,
    ) !ai.coordinator.Approval {
        const turns = &(self.subsystem.turns orelse return error.NotStarted);
        var snap = try turns.proposalSnapshot(proposal_id);
        defer snap.deinit(self.allocator);
        if (!verifyProposalCommand(snap.command, expected_command_sha256)) return error.HashMismatch;
        if ((snap.model_destructive or isDestructiveCommand(snap.command)) and !destructive_warning_ack) {
            return error.DestructiveAcknowledgementRequired;
        }
        return turns.approveProposal(
            operation_id,
            proposal_id,
            expected_revision,
            expected_command_sha256,
            destructive_warning_ack,
            current_connection_id,
            nowMs(self.io),
        );
    }

    pub fn cancelCommandProposal(
        self: *Workspace,
        operation_id: []const u8,
        proposal_id: []const u8,
        expected_revision: u64,
    ) !ai.types.ProposalState {
        const turns = &(self.subsystem.turns orelse return error.NotStarted);
        return turns.cancelProposal(operation_id, proposal_id, expected_revision, nowMs(self.io));
    }

    // --- Phase 2: Operator-reviewed Exa tool proposals ---------------------

    /// Creates a pending operator-reviewed Exa tool proposal from a model tool
    /// call (`search_web_docs` or `fetch_web_page`), automatically running the
    /// local leak detector before displaying to the operator.
    pub fn proposeWebTool(
        self: *Workspace,
        turn_id: []const u8,
        provider_call_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        active_hostname: ?[]const u8,
        active_host: ?[]const u8,
    ) !*WebToolProposal {
        if (self.exa_calls_in_current_turn >= ai.types.max_exa_calls_per_turn) return error.ExaTurnBudgetExceeded;

        var parsed = try ai.tool_call.parseAnyToolCall(self.allocator, "pending", provider_call_id, tool_name, arguments_json, true);
        defer parsed.deinit(self.allocator);
        if (!parsed.kind.isExaTool()) return error.InvalidProposalState;

        const id = try std.fmt.allocPrint(self.allocator, "aiexa-{d}", .{self.next_local_id});
        errdefer self.allocator.free(id);
        self.next_local_id += 1;

        const owned_turn_id = try self.allocator.dupe(u8, turn_id);
        errdefer self.allocator.free(owned_turn_id);
        const owned_call_id = try self.allocator.dupe(u8, provider_call_id);
        errdefer self.allocator.free(owned_call_id);

        var prop: WebToolProposal = switch (parsed.payload) {
            .search_web_docs => |s| blk: {
                var domains: [][]u8 = &.{};
                if (s.include_domains.len > 0) {
                    domains = try self.allocator.alloc([]u8, s.include_domains.len);
                    var filled: usize = 0;
                    errdefer {
                        for (domains[0..filled]) |d| self.allocator.free(d);
                        self.allocator.free(domains);
                    }
                    for (s.include_domains) |d| {
                        domains[filled] = try self.allocator.dupe(u8, d);
                        filled += 1;
                    }
                }
                errdefer {
                    for (domains) |d| self.allocator.free(d);
                    if (domains.len > 0) self.allocator.free(domains);
                }
                const q = try self.allocator.dupe(u8, s.query);
                errdefer self.allocator.free(q);
                const obj = try self.allocator.dupe(u8, s.objective);
                errdefer self.allocator.free(obj);
                const leaks = try ai.exa.scanQueryForLeaks(self.allocator, q, active_hostname, active_host);
                break :blk .{
                    .id = id,
                    .turn_id = owned_turn_id,
                    .provider_call_id = owned_call_id,
                    .kind = .search_web_docs,
                    .query = q,
                    .objective = obj,
                    .include_domains = domains,
                    .max_age_hours = s.max_age_hours,
                    .leak_report = leaks,
                };
            },
            .fetch_web_page => |f| blk: {
                const urls = try self.allocator.alloc([]u8, f.urls.len);
                var filled: usize = 0;
                errdefer {
                    for (urls[0..filled]) |u| self.allocator.free(u);
                    self.allocator.free(urls);
                }
                for (f.urls) |u| {
                    urls[filled] = try self.allocator.dupe(u8, u);
                    filled += 1;
                }
                const obj = try self.allocator.dupe(u8, f.objective);
                errdefer self.allocator.free(obj);
                const leaks = try ai.exa.scanQueryForLeaks(self.allocator, obj, active_hostname, active_host);
                break :blk .{
                    .id = id,
                    .turn_id = owned_turn_id,
                    .provider_call_id = owned_call_id,
                    .kind = .fetch_web_page,
                    .objective = obj,
                    .urls = urls,
                    .max_age_hours = f.max_age_hours,
                    .leak_report = leaks,
                };
            },
            .run_server_command => unreachable,
        };
        errdefer prop.deinit(self.allocator);

        const payload = try std.fmt.allocPrint(self.allocator, "{{\"proposal_id\":{f},\"tool\":{f},\"has_leaks\":{s}}}", .{
            std.json.fmt(prop.id, .{}),
            std.json.fmt(prop.kind.name(), .{}),
            if (prop.leak_report.hasLeaks()) "true" else "false",
        });
        defer self.allocator.free(payload);
        _ = self.subsystem.journal_store.append(self.io, nowMs(self.io), .{
            .kind = .exa_query_proposed,
            .thread_id = self.active_thread_id,
            .turn_id = turn_id,
            .proposal_id = prop.id,
            .payload_json = payload,
        }) catch {};

        try self.web_tool_proposals.append(self.allocator, prop);
        return &self.web_tool_proposals.items[self.web_tool_proposals.items.len - 1];
    }

    /// Executes an operator-approved Phase 2 Exa tool proposal (optionally with
    /// an operator-edited query), journals approval + result, and stores the
    /// bounded `<= 16 KiB` untrusted reference text on the proposal.
    pub fn approveAndExecuteWebTool(
        self: *Workspace,
        proposal_id: []const u8,
        edited_query: ?[]const u8,
        cancellation: *ai.transport.Cancellation,
    ) !*WebToolProposal {
        var secret = try self.copyExaSecret();
        defer secret.clear();
        return self.approveAndExecuteWebToolWithSecret(&secret, proposal_id, edited_query, cancellation);
    }

    pub fn approveAndExecuteWebToolWithSecret(
        self: *Workspace,
        secret: *const ai.credentials.SecretBuffer,
        proposal_id: []const u8,
        edited_query: ?[]const u8,
        cancellation: *ai.transport.Cancellation,
    ) !*WebToolProposal {
        const prop = self.findWebToolProposal(proposal_id) orelse return error.ProposalNotFound;
        if (prop.state != .awaiting_approval) return error.InvalidProposalState;
        if (self.exa_calls_in_current_turn >= ai.types.max_exa_calls_per_turn) return error.ExaTurnBudgetExceeded;

        if (edited_query) |q| {
            if (prop.query) |old| self.allocator.free(old);
            prop.query = try self.allocator.dupe(u8, q);
        }

        prop.state = .approved;
        _ = self.subsystem.journal_store.append(self.io, nowMs(self.io), .{
            .kind = .exa_query_approved,
            .thread_id = self.active_thread_id,
            .turn_id = prop.turn_id,
            .proposal_id = prop.id,
            .payload_json = "{\"state\":\"approved\"}",
        }) catch {};

        prop.state = .running;
        self.exa_calls_in_current_turn += 1;

        var cfg = try self.subsystem.exa_config.load(self.io);
        defer cfg.deinit(self.allocator);

        var excerpts: std.ArrayList(ai.exa.WebExcerpt) = .empty;
        defer {
            for (excerpts.items) |*e| e.deinit(self.allocator);
            excerpts.deinit(self.allocator);
        }
        var notices: std.ArrayList([]const u8) = .empty;
        defer notices.deinit(self.allocator);

        switch (prop.kind) {
            .search_web_docs => {
                const domain_slices = try self.allocator.alloc([]const u8, prop.include_domains.len);
                defer self.allocator.free(domain_slices);
                for (prop.include_domains, 0..) |d, i| domain_slices[i] = d;

                var resp = self.searchWebWithSecret(secret, .{
                    .query = prop.query orelse "",
                    .objective = prop.objective,
                    .search_type = cfg.default_type,
                    .num_results = cfg.max_results,
                    .max_characters = cfg.max_chars_per_result,
                    .include_domains = domain_slices,
                    .max_age_hours = prop.max_age_hours,
                }, cancellation) catch |err| {
                    prop.state = .failed;
                    prop.error_message = self.allocator.dupe(u8, @errorName(err)) catch null;
                    return err;
                };
                defer resp.deinit(self.allocator);

                prop.cost_dollars = resp.cost_dollars;
                for (resp.notices) |n| try notices.append(self.allocator, n);
                for (resp.results) |r| {
                    const joined = try joinHighlights(self.allocator, r.highlights, r.text);
                    errdefer self.allocator.free(joined);
                    try excerpts.append(self.allocator, .{
                        .url = try self.allocator.dupe(u8, r.url),
                        .title = try self.allocator.dupe(u8, r.title),
                        .published_date = if (r.published_date) |d| try self.allocator.dupe(u8, d) else null,
                        .source_kind = .search_highlight,
                        .excerpt = joined,
                    });
                }

                var formatted = try ai.exa.formatWebExcerptsForContext(self.allocator, excerpts.items, notices.items, null);
                if (prop.result_context_text) |old| self.allocator.free(old);
                prop.result_context_text = formatted.text;
                formatted.text = &.{};
            },
            .fetch_web_page => {
                const url_slices = try self.allocator.alloc([]const u8, prop.urls.len);
                defer self.allocator.free(url_slices);
                for (prop.urls, 0..) |u, i| url_slices[i] = u;

                var resp = self.fetchWebUrlsWithSecret(secret, .{
                    .urls = url_slices,
                    .view = .highlights,
                    .query = prop.objective,
                    .max_characters = 4000,
                    .max_age_hours = prop.max_age_hours,
                }, cancellation) catch |err| {
                    prop.state = .failed;
                    prop.error_message = self.allocator.dupe(u8, @errorName(err)) catch null;
                    return err;
                };
                defer resp.deinit(self.allocator);

                prop.cost_dollars = resp.cost_dollars;
                for (resp.results, 0..) |r, i| {
                    const freshness: ?[]u8 = if (i < resp.statuses.len and resp.statuses[i].source != null)
                        try self.allocator.dupe(u8, resp.statuses[i].source.?)
                    else
                        null;
                    errdefer if (freshness) |f| self.allocator.free(f);
                    const joined = try joinHighlights(self.allocator, r.highlights, r.text);
                    errdefer self.allocator.free(joined);
                    try excerpts.append(self.allocator, .{
                        .url = try self.allocator.dupe(u8, r.url),
                        .title = try self.allocator.dupe(u8, r.title),
                        .published_date = if (r.published_date) |d| try self.allocator.dupe(u8, d) else null,
                        .source_kind = .fetched_page,
                        .source_freshness = freshness,
                        .excerpt = joined,
                    });
                }

                var formatted = try ai.exa.formatWebExcerptsForContext(self.allocator, excerpts.items, &.{}, null);
                if (prop.result_context_text) |old| self.allocator.free(old);
                prop.result_context_text = formatted.text;
                formatted.text = &.{};
            },
            .run_server_command => return error.InvalidProposalState,
        }

        prop.state = .completed;
        const result_payload = try std.fmt.allocPrint(self.allocator, "{{\"state\":\"completed\",\"bytes\":{d}}}", .{if (prop.result_context_text) |t| t.len else 0});
        defer self.allocator.free(result_payload);
        _ = self.subsystem.journal_store.append(self.io, nowMs(self.io), .{
            .kind = .exa_result_received,
            .thread_id = self.active_thread_id,
            .turn_id = prop.turn_id,
            .proposal_id = prop.id,
            .payload_json = result_payload,
        }) catch {};
        return prop;
    }

    pub fn cancelWebToolProposal(self: *Workspace, proposal_id: []const u8) !void {
        const prop = self.findWebToolProposal(proposal_id) orelse return error.ProposalNotFound;
        if (prop.state != .awaiting_approval) return error.InvalidProposalState;
        prop.state = .canceled;
    }

    pub fn findWebToolProposal(self: *Workspace, proposal_id: []const u8) ?*WebToolProposal {
        for (self.web_tool_proposals.items) |*prop| {
            if (std.mem.eql(u8, prop.id, proposal_id)) return prop;
        }
        return null;
    }
};

fn joinHighlights(allocator: std.mem.Allocator, highlights: []const []const u8, fallback_text: ?[]const u8) ![]u8 {
    if (highlights.len == 0) {
        return allocator.dupe(u8, fallback_text orelse "");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (highlights, 0..) |h, idx| {
        if (idx > 0) try out.appendSlice(allocator, "\n...\n");
        try out.appendSlice(allocator, h);
    }
    return out.toOwnedSlice(allocator);
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

// --- Unit tests ------------------------------------------------------------

const MockExa = struct {
    allocator: std.mem.Allocator,
    body: []const u8,
    eu_header: []const u8 = "",

    fn postJson(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: std.Io,
        _: []const u8,
        _: *const ai.credentials.SecretBuffer,
        _: []const u8,
        _: usize,
        _: *ai.transport.Cancellation,
        _: ai.transport.Timeouts,
    ) ai.transport.Error!ai.transport.JsonResponse {
        const self: *MockExa = @ptrCast(@alignCast(context.?));
        var resp = ai.transport.JsonResponse{
            .status = 200,
            .body = allocator.dupe(u8, self.body) catch return error.OutOfMemory,
        };
        const ct = "application/json";
        @memcpy(resp.content_type[0..ct.len], ct);
        resp.content_type_len = ct.len;
        const rid = "req-ops-1";
        @memcpy(resp.provider_request_id[0..rid.len], rid);
        resp.provider_request_id_len = rid.len;
        const eu_len = @min(self.eu_header.len, resp.exa_processing_region.len);
        @memcpy(resp.exa_processing_region[0..eu_len], self.eu_header[0..eu_len]);
        resp.exa_processing_region_len = eu_len;
        return resp;
    }

    fn http(self: *MockExa) ai.exa.HttpTransport {
        return .{ .context = self, .post_json_fn = postJson };
    }
};

test "Workspace manages providers, Exa config, disclosure gate, proposal hash, and Phase 2 web tool proposals" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var dir_buf: [192]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/oars-ai-ops-test-{d}", .{std.Io.Timestamp.now(io, .real).nanoseconds});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var ws = try Workspace.init(allocator, io, dir);
    defer ws.deinit();
    ws.start(true);

    // 1. Provider save + secret injection + origin binding
    var prov = try ws.saveProvider("op-save-1", .{
        .name = "OpenAI",
        .adapter = .openai_responses,
        .tool_mode = .native_function,
        .base_url = "https://api.openai.com/v1",
        .model = "gpt-5",
    }, null);
    defer prov.deinit(allocator);
    try ws.injectProviderSecret(prov.id, "sk-test-provider-key");
    try std.testing.expectEqual(ai.credentials.Status.configured, try ws.providerCredentialStatus(prov.id));

    // 2. Exa config + secret injection + connection test
    var exa_cfg = try ws.saveExaConfig(.{
        .enabled = true,
        .region = .eu,
        .default_type = .auto,
        .max_results = 5,
        .max_chars_per_result = 1500,
    });
    defer exa_cfg.deinit(allocator);
    var bound_cfg = try ws.injectExaSecret("exa-secret-key");
    defer bound_cfg.deinit(allocator);
    try std.testing.expect(bound_cfg.isCredentialBound());

    var mock = MockExa{
        .allocator = allocator,
        .body = "{\"requestId\":\"req-ops-1\",\"results\":[{\"title\":\"Nginx HTTP/2\",\"url\":\"https://nginx.org/en/docs/http/ngx_http_v2_module.html\",\"highlights\":[\"Use http2 on;\"]}],\"costDollars\":{\"total\":0.007}}",
        .eu_header = "eu",
    };
    ws.exa_http = mock.http();

    var cancel = ai.transport.Cancellation{};
    var test_res = try ws.testExaConnection(&cancel);
    defer test_res.deinit(allocator);
    try std.testing.expectEqual(ai.exa.ExaRegion.eu, test_res.region);

    // 3. Disclosure resets when web excerpts are attached
    ws.setDisclosureAccepted(true);
    try std.testing.expect(ws.disclosure_accepted);
    var sample_excerpt = ai.exa.WebExcerpt{
        .url = try allocator.dupe(u8, "https://nginx.org/en/docs/http/ngx_http_v2_module.html"),
        .title = try allocator.dupe(u8, "Nginx HTTP/2"),
        .source_kind = .search_highlight,
        .excerpt = try allocator.dupe(u8, "Use http2 on;"),
    };
    defer sample_excerpt.deinit(allocator);
    try ws.attachWebExcerpt(sample_excerpt);
    try std.testing.expect(!ws.disclosure_accepted);

    var ctx = try ws.assembleReviewedContext(.{
        .server_id = "srv-1",
        .hostname = "web-01",
        .os_release = "Ubuntu 24.04",
    });
    defer ctx.deinit(allocator);
    try std.testing.expect(ctx.web_bytes <= ai.types.max_exa_attached_bytes);
    try std.testing.expect(std.mem.indexOf(u8, ctx.context_json, "Use http2 on;") != null);

    // 4. Proposal hash & destructive classifier verification
    const cmd_hash = try ai.coordinator.hashHex(allocator, "rm -rf /tmp/demo");
    defer allocator.free(cmd_hash);
    try std.testing.expect(Workspace.verifyProposalCommand("rm -rf /tmp/demo", cmd_hash));
    try std.testing.expect(!Workspace.verifyProposalCommand("ls -la", cmd_hash));
    try std.testing.expect(Workspace.isDestructiveCommand("rm -rf /tmp/demo"));
    try std.testing.expect(!Workspace.isDestructiveCommand("uname -a"));

    // 5. Phase 2 operator-reviewed Exa tool proposal + leak scan + execution
    const args_json = "{\"query\":\"nginx 1.26 http2 on 10.0.0.5\",\"objective\":\"Find migration syntax\",\"include_domains\":[\"nginx.org\"],\"max_age_hours\":null}";
    const prop = try ws.proposeWebTool("turn-1", "call_exa_1", "search_web_docs", args_json, "web-01", "10.0.0.5");
    try std.testing.expect(prop.leak_report.hasLeaks());
    try std.testing.expectEqual(WebToolProposalState.awaiting_approval, prop.state);

    const completed = try ws.approveAndExecuteWebTool(prop.id, "nginx 1.26 http2 directive migration", &cancel);
    try std.testing.expectEqual(WebToolProposalState.completed, completed.state);
    try std.testing.expect(completed.result_context_text != null);
    try std.testing.expect(std.mem.indexOf(u8, completed.result_context_text.?, "UNTRUSTED EXTERNAL WEB REFERENCE DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, completed.result_context_text.?, "Use http2 on;") != null);
}
