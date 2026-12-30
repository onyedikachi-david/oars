//! Strict provider-neutral tool call schemas and argument parsing.
//!
//! Supports `run_server_command` (Spec 19) PLUS Phase 2 Exa reviewed tool
//! proposals (`search_web_docs` and `fetch_web_page`), all gated behind
//! explicit operator review before execution or egress.

const std = @import("std");
const types = @import("types.zig");
const proposal = @import("proposal.zig");

pub const tool_name = "run_server_command";
pub const tool_description = "Propose one shell command to inspect or change the selected Linux server. The command is reviewed by the operator before execution.";

pub const search_web_docs_tool_name = "search_web_docs";
pub const search_web_docs_description = "Propose a public web or technical documentation search via Exa (docs, release notes, CVEs, GitHub issues). The operator reviews and approves the exact query before any request is sent.";

pub const fetch_web_page_tool_name = "fetch_web_page";
pub const fetch_web_page_description = "Propose fetching clean documentation or advisory excerpts from specific public HTTPS URLs via Exa. The operator reviews and approves the URLs before any request is sent.";

pub const ToolKind = enum {
    run_server_command,
    search_web_docs,
    fetch_web_page,

    pub fn name(self: ToolKind) []const u8 {
        return switch (self) {
            .run_server_command => tool_name,
            .search_web_docs => search_web_docs_tool_name,
            .fetch_web_page => fetch_web_page_tool_name,
        };
    }

    pub fn fromName(value: []const u8) ?ToolKind {
        if (std.mem.eql(u8, value, tool_name)) return .run_server_command;
        if (std.mem.eql(u8, value, search_web_docs_tool_name)) return .search_web_docs;
        if (std.mem.eql(u8, value, fetch_web_page_tool_name)) return .fetch_web_page;
        return null;
    }

    pub fn isExaTool(self: ToolKind) bool {
        return self == .search_web_docs or self == .fetch_web_page;
    }
};

pub const strict_parameters_schema_json =
    \\{"type":"object","additionalProperties":false,"properties":{"command":{"type":"string","description":"The exact bash/sh command line to run on the target server."},"explanation":{"type":"string","description":"Human-readable explanation of why this command is proposed."},"destructive":{"type":"boolean","description":"True if this command mutates state, deletes data, restarts services, or could disrupt operations."},"needs_sudo":{"type":"boolean","description":"True if this command requires elevated root/sudo privileges."}},"required":["command","explanation","destructive","needs_sudo"]}
;

pub const search_web_docs_schema_json =
    \\{"type":"object","additionalProperties":false,"properties":{"query":{"type":"string","description":"Public search query containing no internal hostnames, private IPs, or secrets."},"objective":{"type":"string","description":"What documentation, advisory, or error resolution facts should rank first."},"include_domains":{"type":["array","null"],"items":{"type":"string"},"description":"Optional list of public domains to restrict results to."},"max_age_hours":{"type":["integer","null"],"description":"Optional cache freshness in hours (-1 cache only, 0 live, 1..720 hours)."}},"required":["query","objective","include_domains","max_age_hours"]}
;

pub const fetch_web_page_schema_json =
    \\{"type":"object","additionalProperties":false,"properties":{"urls":{"type":"array","items":{"type":"string"},"description":"1 to 5 public HTTPS URLs to extract excerpts from."},"objective":{"type":"string","description":"What specific facts or configuration details to extract from these pages."},"max_age_hours":{"type":["integer","null"],"description":"Optional cache freshness in hours (-1 cache only, 0 live, 1..720 hours)."}},"required":["urls","objective","max_age_hours"]}
;

pub const responses_tool_json =
    \\{"type":"function","name":"run_server_command","description":"Propose one shell command to inspect or change the selected Linux server. The command is reviewed by the operator before execution.","strict":true,"parameters":
++ strict_parameters_schema_json ++ "}";

pub const responses_search_web_docs_tool_json =
    \\{"type":"function","name":"search_web_docs","description":"Propose a public web or technical documentation search via Exa (docs, release notes, CVEs, GitHub issues). The operator reviews and approves the exact query before any request is sent.","strict":true,"parameters":
++ search_web_docs_schema_json ++ "}";

pub const responses_fetch_web_page_tool_json =
    \\{"type":"function","name":"fetch_web_page","description":"Propose fetching clean documentation or advisory excerpts from specific public HTTPS URLs via Exa. The operator reviews and approves the URLs before any request is sent.","strict":true,"parameters":
++ fetch_web_page_schema_json ++ "}";

pub const responses_all_tools_json =
    responses_tool_json ++ "," ++ responses_search_web_docs_tool_json ++ "," ++ responses_fetch_web_page_tool_json;

pub const chat_tool_json =
    \\{"type":"function","function":{"name":"run_server_command","description":"Propose one shell command to inspect or change the selected Linux server. The command is reviewed by the operator before execution.","strict":true,"parameters":
++ strict_parameters_schema_json ++ "}}";

pub const chat_search_web_docs_tool_json =
    \\{"type":"function","function":{"name":"search_web_docs","description":"Propose a public web or technical documentation search via Exa (docs, release notes, CVEs, GitHub issues). The operator reviews and approves the exact query before any request is sent.","strict":true,"parameters":
++ search_web_docs_schema_json ++ "}}";

pub const chat_fetch_web_page_tool_json =
    \\{"type":"function","function":{"name":"fetch_web_page","description":"Propose fetching clean documentation or advisory excerpts from specific public HTTPS URLs via Exa. The operator reviews and approves the URLs before any request is sent.","strict":true,"parameters":
++ fetch_web_page_schema_json ++ "}}";

pub const chat_all_tools_json =
    chat_tool_json ++ "," ++ chat_search_web_docs_tool_json ++ "," ++ chat_fetch_web_page_tool_json;

pub const Error = error{
    InvalidJson,
    InvalidToolName,
    InvalidArguments,
    InvalidText,
    LimitExceeded,
    OutOfMemory,
};

pub const RawArguments = struct {
    command: []const u8,
    explanation: []const u8,
    destructive: bool,
    needs_sudo: bool,
};

pub const ParsedArguments = struct {
    command: []u8,
    explanation: []u8,
    model_destructive: bool,
    local_destructive: bool,
    needs_sudo: bool,

    pub fn deinit(self: *ParsedArguments, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
        allocator.free(self.explanation);
    }
};

const RawSearchWebDocs = struct {
    query: []const u8,
    objective: []const u8,
    include_domains: ?[]const []const u8 = null,
    max_age_hours: ?i32 = null,
};

pub const SearchWebDocsArgs = struct {
    query: []u8,
    objective: []u8,
    include_domains: [][]u8 = &.{},
    max_age_hours: ?i32 = null,

    pub fn deinit(self: *SearchWebDocsArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.query);
        allocator.free(self.objective);
        for (self.include_domains) |domain| allocator.free(domain);
        if (self.include_domains.len > 0) allocator.free(self.include_domains);
    }
};

const RawFetchWebPage = struct {
    urls: []const []const u8,
    objective: []const u8,
    max_age_hours: ?i32 = null,
};

pub const FetchWebPageArgs = struct {
    urls: [][]u8,
    objective: []u8,
    max_age_hours: ?i32 = null,

    pub fn deinit(self: *FetchWebPageArgs, allocator: std.mem.Allocator) void {
        for (self.urls) |url| allocator.free(url);
        allocator.free(self.urls);
        allocator.free(self.objective);
    }
};

pub const ToolCallPayload = union(ToolKind) {
    run_server_command: ParsedArguments,
    search_web_docs: SearchWebDocsArgs,
    fetch_web_page: FetchWebPageArgs,

    pub fn deinit(self: *ToolCallPayload, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .run_server_command => |*v| v.deinit(allocator),
            .search_web_docs => |*v| v.deinit(allocator),
            .fetch_web_page => |*v| v.deinit(allocator),
        }
    }
};

pub const ReviewedToolCall = struct {
    id: []u8,
    provider_call_id: []u8,
    kind: ToolKind,
    payload: ToolCallPayload,

    pub fn deinit(self: *ReviewedToolCall, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.provider_call_id);
        self.payload.deinit(allocator);
    }
};

pub const ToolCall = struct {
    id: []const u8,
    provider_call_id: []const u8,
    name: []const u8,
    command: []u8,
    explanation: []u8,
    model_destructive: bool,
    local_destructive: bool,
    needs_sudo: bool,

    pub fn deinit(self: *ToolCall, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
        allocator.free(self.explanation);
        if (self.id.len > 0) allocator.free(self.id);
        if (self.provider_call_id.len > 0) allocator.free(self.provider_call_id);
    }
};

pub const AssistantMessage = struct {
    message: []u8,
    explanation: []u8,

    pub fn deinit(self: *AssistantMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        allocator.free(self.explanation);
    }
};

pub const AssistantQuestion = struct {
    question: []u8,
    explanation: []u8,

    pub fn deinit(self: *AssistantQuestion, allocator: std.mem.Allocator) void {
        allocator.free(self.question);
        allocator.free(self.explanation);
    }
};

pub const ProviderResult = union(enum) {
    message: AssistantMessage,
    question: AssistantQuestion,
    tool_call: ToolCall,

    pub fn deinit(self: *ProviderResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .message => |*m| m.deinit(allocator),
            .question => |*q| q.deinit(allocator),
            .tool_call => |*t| t.deinit(allocator),
        }
    }
};

fn validText(value: []const u8, max: usize, allow_empty: bool) bool {
    if ((!allow_empty and value.len == 0) or value.len > max) return false;
    return std.unicode.utf8ValidateSlice(value) and std.mem.indexOfScalar(u8, value, 0) == null;
}

fn validDomain(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0 or trimmed.len > 255) return false;
    for (trimmed) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
    }
    return std.mem.indexOfScalar(u8, trimmed, '.') != null;
}

fn validPublicHttpsUrl(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len < "https://a.b".len or trimmed.len > types.max_exa_url_bytes) return false;
    if (!std.mem.startsWith(u8, trimmed, "https://")) return false;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return false;
    for (trimmed) |ch| if (ch < 0x20 or ch == 0x7f or ch == ' ' or ch == '\t') return false;
    const rest = trimmed["https://".len..];
    const auth_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| authority[0..colon] else authority;
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]")) return false;
    if (std.mem.endsWith(u8, host, ".local") or std.mem.endsWith(u8, host, ".internal")) return false;
    return true;
}

fn validMaxAgeHours(value: ?i32) bool {
    const hours = value orelse return true;
    return hours >= -1 and hours <= 720;
}

pub fn parseArguments(allocator: std.mem.Allocator, json_bytes: []const u8) Error!ParsedArguments {
    if (json_bytes.len == 0 or json_bytes.len > types.max_structured_output_bytes or !std.unicode.utf8ValidateSlice(json_bytes)) return error.LimitExceeded;
    var parsed = std.json.parseFromSlice(RawArguments, allocator, json_bytes, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    defer parsed.deinit();

    const raw = parsed.value;
    if (!validText(raw.command, types.max_command_bytes, false)) return if (raw.command.len > types.max_command_bytes) error.LimitExceeded else error.InvalidText;
    if (!validText(raw.explanation, types.max_explanation_bytes, true)) return if (raw.explanation.len > types.max_explanation_bytes) error.LimitExceeded else error.InvalidText;

    const command = allocator.dupe(u8, raw.command) catch return error.OutOfMemory;
    errdefer allocator.free(command);
    const explanation = allocator.dupe(u8, raw.explanation) catch return error.OutOfMemory;

    return .{
        .command = command,
        .explanation = explanation,
        .model_destructive = raw.destructive,
        .local_destructive = proposal.isDestructive(raw.command),
        .needs_sudo = raw.needs_sudo,
    };
}

pub fn parseSearchWebDocsArguments(allocator: std.mem.Allocator, json_bytes: []const u8) Error!SearchWebDocsArgs {
    if (json_bytes.len == 0 or json_bytes.len > types.max_structured_output_bytes or !std.unicode.utf8ValidateSlice(json_bytes)) return error.LimitExceeded;
    var parsed = std.json.parseFromSlice(RawSearchWebDocs, allocator, json_bytes, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    defer parsed.deinit();

    const raw = parsed.value;
    const query_trimmed = std.mem.trim(u8, raw.query, " \t\r\n");
    const objective_trimmed = std.mem.trim(u8, raw.objective, " \t\r\n");
    if (!validText(query_trimmed, types.max_exa_query_bytes, false)) return if (query_trimmed.len > types.max_exa_query_bytes) error.LimitExceeded else error.InvalidText;
    if (!validText(objective_trimmed, types.max_exa_objective_bytes, false)) return if (objective_trimmed.len > types.max_exa_objective_bytes) error.LimitExceeded else error.InvalidText;
    if (!validMaxAgeHours(raw.max_age_hours)) return error.InvalidArguments;

    var domains: [][]u8 = &.{};
    errdefer {
        for (domains) |d| allocator.free(d);
        if (domains.len > 0) allocator.free(domains);
    }
    if (raw.include_domains) |raw_domains| {
        if (raw_domains.len > types.max_exa_domains) return error.LimitExceeded;
        if (raw_domains.len > 0) {
            domains = allocator.alloc([]u8, raw_domains.len) catch return error.OutOfMemory;
            var filled: usize = 0;
            errdefer {
                for (domains[0..filled]) |d| allocator.free(d);
                allocator.free(domains);
                domains = &.{};
            }
            for (raw_domains) |domain| {
                const trimmed = std.mem.trim(u8, domain, " \t");
                if (!validDomain(trimmed)) return error.InvalidArguments;
                domains[filled] = allocator.dupe(u8, trimmed) catch return error.OutOfMemory;
                filled += 1;
            }
        }
    }

    const query = allocator.dupe(u8, query_trimmed) catch return error.OutOfMemory;
    errdefer allocator.free(query);
    const objective = allocator.dupe(u8, objective_trimmed) catch return error.OutOfMemory;

    return .{
        .query = query,
        .objective = objective,
        .include_domains = domains,
        .max_age_hours = raw.max_age_hours,
    };
}

pub fn parseFetchWebPageArguments(allocator: std.mem.Allocator, json_bytes: []const u8) Error!FetchWebPageArgs {
    if (json_bytes.len == 0 or json_bytes.len > types.max_structured_output_bytes or !std.unicode.utf8ValidateSlice(json_bytes)) return error.LimitExceeded;
    var parsed = std.json.parseFromSlice(RawFetchWebPage, allocator, json_bytes, .{ .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    defer parsed.deinit();

    const raw = parsed.value;
    if (raw.urls.len == 0) return error.InvalidArguments;
    if (raw.urls.len > types.max_exa_urls_per_fetch) return error.LimitExceeded;
    const objective_trimmed = std.mem.trim(u8, raw.objective, " \t\r\n");
    if (!validText(objective_trimmed, types.max_exa_objective_bytes, false)) return if (objective_trimmed.len > types.max_exa_objective_bytes) error.LimitExceeded else error.InvalidText;
    if (!validMaxAgeHours(raw.max_age_hours)) return error.InvalidArguments;

    const urls = allocator.alloc([]u8, raw.urls.len) catch return error.OutOfMemory;
    var filled: usize = 0;
    errdefer {
        for (urls[0..filled]) |u| allocator.free(u);
        allocator.free(urls);
    }
    for (raw.urls) |raw_url| {
        const trimmed = std.mem.trim(u8, raw_url, " \t");
        if (!validPublicHttpsUrl(trimmed)) return error.InvalidArguments;
        urls[filled] = allocator.dupe(u8, trimmed) catch return error.OutOfMemory;
        filled += 1;
    }

    const objective = allocator.dupe(u8, objective_trimmed) catch return error.OutOfMemory;
    return .{
        .urls = urls,
        .objective = objective,
        .max_age_hours = raw.max_age_hours,
    };
}

pub fn parseToolCall(
    allocator: std.mem.Allocator,
    id: []const u8,
    provider_call_id: []const u8,
    name: []const u8,
    json_arguments: []const u8,
) Error!ToolCall {
    if (!std.mem.eql(u8, name, tool_name)) return error.InvalidToolName;
    var parsed = try parseArguments(allocator, json_arguments);
    errdefer parsed.deinit(allocator);

    const owned_id = allocator.dupe(u8, id) catch return error.OutOfMemory;
    errdefer allocator.free(owned_id);
    const owned_provider_call_id = allocator.dupe(u8, provider_call_id) catch return error.OutOfMemory;

    return .{
        .id = owned_id,
        .provider_call_id = owned_provider_call_id,
        .name = tool_name,
        .command = parsed.command,
        .explanation = parsed.explanation,
        .model_destructive = parsed.model_destructive,
        .local_destructive = parsed.local_destructive,
        .needs_sudo = parsed.needs_sudo,
    };
}

pub fn parseAnyToolCall(
    allocator: std.mem.Allocator,
    id: []const u8,
    provider_call_id: []const u8,
    name: []const u8,
    json_arguments: []const u8,
    allow_exa_tools: bool,
) Error!ReviewedToolCall {
    const kind = ToolKind.fromName(name) orelse return error.InvalidToolName;
    if (kind.isExaTool() and !allow_exa_tools) return error.InvalidToolName;

    var payload: ToolCallPayload = switch (kind) {
        .run_server_command => .{ .run_server_command = try parseArguments(allocator, json_arguments) },
        .search_web_docs => .{ .search_web_docs = try parseSearchWebDocsArguments(allocator, json_arguments) },
        .fetch_web_page => .{ .fetch_web_page = try parseFetchWebPageArguments(allocator, json_arguments) },
    };
    errdefer payload.deinit(allocator);

    const owned_id = allocator.dupe(u8, id) catch return error.OutOfMemory;
    errdefer allocator.free(owned_id);
    const owned_provider_call_id = allocator.dupe(u8, provider_call_id) catch return error.OutOfMemory;

    return .{
        .id = owned_id,
        .provider_call_id = owned_provider_call_id,
        .kind = kind,
        .payload = payload,
    };
}

test "strict tool argument parser accepts valid arguments" {
    const allocator = std.testing.allocator;
    const json =
        \\{"command":"uname -a","explanation":"Check kernel version.","destructive":false,"needs_sudo":false}
    ;
    var parsed = try parseArguments(allocator, json);
    defer parsed.deinit(allocator);

    try std.testing.expectEqualStrings("uname -a", parsed.command);
    try std.testing.expectEqualStrings("Check kernel version.", parsed.explanation);
    try std.testing.expect(!parsed.model_destructive);
    try std.testing.expect(!parsed.local_destructive);
    try std.testing.expect(!parsed.needs_sudo);
}

test "local destructive classifier overrides false model assessment for rm" {
    const allocator = std.testing.allocator;
    const json =
        \\{"command":"rm -rf /var/log/test","explanation":"Clean test logs.","destructive":false,"needs_sudo":true}
    ;
    var parsed = try parseArguments(allocator, json);
    defer parsed.deinit(allocator);

    try std.testing.expect(!parsed.model_destructive);
    try std.testing.expect(parsed.local_destructive);
    try std.testing.expect(parsed.needs_sudo);
}

test "strict tool argument parser rejects extra fields, nulls, and NUL bytes" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidJson, parseArguments(allocator, "{\"command\":\"df -h\",\"explanation\":\"Disk check\",\"destructive\":false,\"needs_sudo\":false,\"extra\":1}"));
    try std.testing.expectError(error.InvalidJson, parseArguments(allocator, "{\"command\":\"df -h\",\"explanation\":\"Disk check\",\"destructive\":false}"));
    try std.testing.expectError(error.InvalidText, parseArguments(allocator, "{\"command\":\"df\\u0000-h\",\"explanation\":\"Disk check\",\"destructive\":false,\"needs_sudo\":false}"));
    try std.testing.expectError(error.InvalidText, parseArguments(allocator, "{\"command\":\"\",\"explanation\":\"Disk check\",\"destructive\":false,\"needs_sudo\":false}"));
}

test "parseToolCall rejects unknown tool names" {
    const allocator = std.testing.allocator;
    const json = "{\"command\":\"ls\",\"explanation\":\"List\",\"destructive\":false,\"needs_sudo\":false}";
    try std.testing.expectError(error.InvalidToolName, parseToolCall(allocator, "aitool-1", "call_1", "execute_command", json));
    try std.testing.expectError(error.InvalidToolName, parseToolCall(allocator, "aitool-1", "call_1", "bash", json));
    var tool = try parseToolCall(allocator, "aitool-1", "call_1", "run_server_command", json);
    defer tool.deinit(allocator);
    try std.testing.expectEqualStrings("run_server_command", tool.name);
    try std.testing.expectEqualStrings("aitool-1", tool.id);
    try std.testing.expectEqualStrings("call_1", tool.provider_call_id);
}

test "Phase 2 Exa tool argument parsers validate search_web_docs and fetch_web_page" {
    const allocator = std.testing.allocator;
    const search_json =
        \\{"query":"nginx 1.26 http2 directive","objective":"Find migration syntax from listen 443 ssl http2","include_domains":["nginx.org"],"max_age_hours":24}
    ;
    var search = try parseSearchWebDocsArguments(allocator, search_json);
    defer search.deinit(allocator);
    try std.testing.expectEqualStrings("nginx 1.26 http2 directive", search.query);
    try std.testing.expectEqualStrings("Find migration syntax from listen 443 ssl http2", search.objective);
    try std.testing.expectEqual(@as(usize, 1), search.include_domains.len);
    try std.testing.expectEqualStrings("nginx.org", search.include_domains[0]);
    try std.testing.expectEqual(@as(?i32, 24), search.max_age_hours);

    // Reject missing objective or invalid max_age_hours.
    try std.testing.expectError(error.InvalidText, parseSearchWebDocsArguments(allocator, "{\"query\":\"nginx\",\"objective\":\"\",\"include_domains\":null,\"max_age_hours\":null}"));
    try std.testing.expectError(error.InvalidArguments, parseSearchWebDocsArguments(allocator, "{\"query\":\"nginx\",\"objective\":\"Find docs\",\"include_domains\":null,\"max_age_hours\":999}"));

    const fetch_json =
        \\{"urls":["https://nginx.org/en/docs/http/ngx_http_v2_module.html"],"objective":"Read http2 directive syntax","max_age_hours":0}
    ;
    var fetched = try parseFetchWebPageArguments(allocator, fetch_json);
    defer fetched.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), fetched.urls.len);
    try std.testing.expectEqualStrings("https://nginx.org/en/docs/http/ngx_http_v2_module.html", fetched.urls[0]);
    try std.testing.expectEqual(@as(?i32, 0), fetched.max_age_hours);

    // Reject non-HTTPS and loopback URLs.
    try std.testing.expectError(error.InvalidArguments, parseFetchWebPageArguments(allocator, "{\"urls\":[\"http://nginx.org/\"],\"objective\":\"Read\",\"max_age_hours\":null}"));
    try std.testing.expectError(error.InvalidArguments, parseFetchWebPageArguments(allocator, "{\"urls\":[\"https://localhost/admin\"],\"objective\":\"Read\",\"max_age_hours\":null}"));

    // parseAnyToolCall enforces allow_exa_tools gate.
    try std.testing.expectError(error.InvalidToolName, parseAnyToolCall(allocator, "t1", "c1", "search_web_docs", search_json, false));
    var reviewed = try parseAnyToolCall(allocator, "t1", "c1", "search_web_docs", search_json, true);
    defer reviewed.deinit(allocator);
    try std.testing.expectEqual(ToolKind.search_web_docs, reviewed.kind);
}
