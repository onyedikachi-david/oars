//! OpenAI-compatible Chat Completions request and SSE adapter.
//!
//! Supports `run_server_command` and optional Phase 2 Exa reviewed tool
//! proposals (`search_web_docs`, `fetch_web_page`) in `.native_function` mode.

const std = @import("std");
const types = @import("types.zig");
const provider = @import("provider.zig");
const proposal = @import("proposal.zig");
const tool_call = @import("tool_call.zig");
const sse = @import("sse.zig");

pub const endpoint_suffix = "/chat/completions";

pub const Error = error{
    InvalidInput,
    RequestTooLarge,
    InvalidJson,
    InvalidToolName,
    InconsistentItem,
    MalformedChunk,
    MultipleChoices,
    ToolCallRejected,
    DuplicateTerminal,
    MissingTerminal,
    Refused,
    Incomplete,
    OutputInvalid,
    OutputTooLarge,
    OutOfMemory,
};

const NativeToolChoice = enum { auto, force };

pub fn buildRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: provider.InstructionRole,
    mode: provider.StructuredOutput,
    instructions: []const u8,
    user_text: []const u8,
) Error![]u8 {
    return buildRequestWithContinuation(allocator, model, role, mode, instructions, user_text, "[]");
}

pub fn buildRequestWithContinuation(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: provider.InstructionRole,
    mode: provider.StructuredOutput,
    instructions: []const u8,
    user_text: []const u8,
    continuation_json: []const u8,
) Error![]u8 {
    return buildRequestWithMode(allocator, model, role, mode, instructions, user_text, continuation_json, .structured_result);
}

pub fn buildRequestWithMode(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    mode: ?provider.StructuredOutput,
    instructions: []const u8,
    user_text: []const u8,
    continuation_json: []const u8,
    tool_mode: types.ToolMode,
) Error![]u8 {
    return buildRequestWithOptions(allocator, model, role, mode, instructions, user_text, continuation_json, tool_mode, .auto, false);
}

pub fn buildRequestWithTools(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    mode: ?provider.StructuredOutput,
    instructions: []const u8,
    user_text: []const u8,
    continuation_json: []const u8,
    tool_mode: types.ToolMode,
    include_exa_tools: bool,
) Error![]u8 {
    return buildRequestWithOptions(allocator, model, role, mode, instructions, user_text, continuation_json, tool_mode, .auto, include_exa_tools);
}

pub fn buildCapabilityTestRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    instructions: []const u8,
    user_text: []const u8,
) Error![]u8 {
    return buildRequestWithOptions(allocator, model, role, null, instructions, user_text, "[]", .native_function, .force, false);
}

fn buildRequestWithOptions(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    mode: ?provider.StructuredOutput,
    instructions: []const u8,
    user_text: []const u8,
    continuation_json: []const u8,
    tool_mode: types.ToolMode,
    native_choice: NativeToolChoice,
    include_exa_tools: bool,
) Error![]u8 {
    if (!validText(model, 256) or !validText(instructions, types.max_message_bytes) or !validText(user_text, types.max_request_body_bytes)) return error.InvalidInput;
    if (continuation_json.len > types.max_continuation_bytes) return error.RequestTooLarge;
    var continuation = std.json.parseFromSlice(std.json.Value, allocator, continuation_json, .{}) catch return error.InvalidInput;
    defer continuation.deinit();
    if (continuation.value != .array) return error.InvalidInput;

    const actual_role = role orelse .system;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    writer.writeAll("{\"model\":") catch return error.OutOfMemory;
    std.json.Stringify.value(model, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"stream\":true,\"messages\":[{\"role\":") catch return error.OutOfMemory;
    std.json.Stringify.value(@tagName(actual_role), .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"content\":") catch return error.OutOfMemory;
    std.json.Stringify.value(instructions, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}") catch return error.OutOfMemory;

    for (continuation.value.array.items) |message| {
        writer.writeAll(",") catch return error.OutOfMemory;
        std.json.Stringify.value(message, .{}, writer) catch return error.OutOfMemory;
    }

    writer.writeAll(",{\"role\":\"user\",\"content\":") catch return error.OutOfMemory;
    std.json.Stringify.value(user_text, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}]") catch return error.OutOfMemory;

    switch (tool_mode) {
        .structured_result => {
            const actual_mode = mode orelse .json_schema;
            writer.writeAll(",\"response_format\":") catch return error.OutOfMemory;
            switch (actual_mode) {
                .json_schema => {
                    writer.writeAll("{\"type\":\"json_schema\",\"json_schema\":{\"name\":") catch return error.OutOfMemory;
                    std.json.Stringify.value(proposal.schema_name, .{}, writer) catch return error.OutOfMemory;
                    writer.writeAll(",\"strict\":true,\"schema\":") catch return error.OutOfMemory;
                    writer.writeAll(proposal.strict_schema_json) catch return error.OutOfMemory;
                    writer.writeAll("}}") catch return error.OutOfMemory;
                },
                .json_object => writer.writeAll("{\"type\":\"json_object\"}") catch return error.OutOfMemory,
            }
            writer.writeAll("}") catch return error.OutOfMemory;
        },
        .native_function => {
            writer.writeAll(",\"tools\":[") catch return error.OutOfMemory;
            if (include_exa_tools and native_choice == .auto) {
                writer.writeAll(tool_call.chat_all_tools_json) catch return error.OutOfMemory;
            } else {
                writer.writeAll(tool_call.chat_tool_json) catch return error.OutOfMemory;
            }
            writer.writeAll("],\"tool_choice\":") catch return error.OutOfMemory;
            switch (native_choice) {
                .auto => writer.writeAll("\"auto\"") catch return error.OutOfMemory,
                .force => writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":\"run_server_command\"}}") catch return error.OutOfMemory,
            }
            writer.writeAll(",\"parallel_tool_calls\":false}") catch return error.OutOfMemory;
        },
    }

    if (writer.buffered().len > types.max_request_body_bytes) return error.RequestTooLarge;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn buildContinuationRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    instructions: []const u8,
    continuation_json: []const u8,
    tool_call_id: []const u8,
    output: []const u8,
) Error![]u8 {
    return buildContinuationRequestWithTools(allocator, model, role, instructions, continuation_json, tool_call_id, output, false);
}

pub fn buildContinuationRequestWithTools(
    allocator: std.mem.Allocator,
    model: []const u8,
    role: ?provider.InstructionRole,
    instructions: []const u8,
    continuation_json: []const u8,
    tool_call_id: []const u8,
    output: []const u8,
    include_exa_tools: bool,
) Error![]u8 {
    if (!validText(model, 256) or !validText(instructions, types.max_message_bytes) or !validText(tool_call_id, 128)) return error.InvalidInput;
    if (continuation_json.len > types.max_continuation_bytes or output.len > types.max_structured_output_bytes) return error.RequestTooLarge;

    var continuation = std.json.parseFromSlice(std.json.Value, allocator, continuation_json, .{}) catch return error.InvalidInput;
    defer continuation.deinit();
    if (continuation.value != .array) return error.InvalidInput;

    const actual_role = role orelse .system;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    writer.writeAll("{\"model\":") catch return error.OutOfMemory;
    std.json.Stringify.value(model, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"stream\":true,\"messages\":[{\"role\":") catch return error.OutOfMemory;
    std.json.Stringify.value(@tagName(actual_role), .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"content\":") catch return error.OutOfMemory;
    std.json.Stringify.value(instructions, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}") catch return error.OutOfMemory;

    for (continuation.value.array.items) |message| {
        writer.writeAll(",") catch return error.OutOfMemory;
        std.json.Stringify.value(message, .{}, writer) catch return error.OutOfMemory;
    }

    writer.writeAll(",{\"role\":\"tool\",\"tool_call_id\":") catch return error.OutOfMemory;
    std.json.Stringify.value(tool_call_id, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"content\":") catch return error.OutOfMemory;
    std.json.Stringify.value(output, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}],\"tools\":[") catch return error.OutOfMemory;
    if (include_exa_tools) {
        writer.writeAll(tool_call.chat_all_tools_json) catch return error.OutOfMemory;
    } else {
        writer.writeAll(tool_call.chat_tool_json) catch return error.OutOfMemory;
    }
    writer.writeAll("],\"tool_choice\":\"none\",\"parallel_tool_calls\":false}") catch return error.OutOfMemory;

    if (writer.buffered().len > types.max_request_body_bytes) return error.RequestTooLarge;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn validText(value: []const u8, max: usize) bool {
    return value.len > 0 and value.len <= max and std.unicode.utf8ValidateSlice(value) and std.mem.indexOfScalar(u8, value, 0) == null;
}

const ToolCallFunction = struct {
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const ToolCallDelta = struct {
    index: usize,
    id: ?[]const u8 = null,
    type: ?[]const u8 = null,
    function: ?ToolCallFunction = null,
};

const Delta = struct {
    role: ?[]const u8 = null,
    content: ?[]const u8 = null,
    refusal: ?[]const u8 = null,
    tool_calls: ?[]const ToolCallDelta = null,
    function_call: ?std.json.Value = null,
};

const Choice = struct {
    index: usize,
    delta: Delta,
    finish_reason: ?[]const u8 = null,
};

const Chunk = struct {
    id: []const u8,
    choices: []const Choice,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    tool_mode: types.ToolMode = .structured_result,
    is_continuation: bool = false,
    allow_exa_tools: bool = false,
    output: std.ArrayList(u8) = .empty,
    saw_chunk: bool = false,
    saw_stop: bool = false,
    saw_tool_calls_finish: bool = false,
    saw_done: bool = false,
    saw_refusal: bool = false,
    incomplete: bool = false,
    result: ?proposal.Validated = null,

    tool_call_id: ?[]u8 = null,
    tool_call_name: ?[]u8 = null,
    tool_call_arguments: std.ArrayList(u8) = .empty,
    saw_tool_call: bool = false,
    saw_tool_call_type: bool = false,
    preamble: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator, .tool_mode = .structured_result, .is_continuation = false };
    }

    pub fn initWithMode(allocator: std.mem.Allocator, tool_mode: types.ToolMode, is_continuation: bool) State {
        return .{ .allocator = allocator, .tool_mode = tool_mode, .is_continuation = is_continuation };
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, tool_mode: types.ToolMode, is_continuation: bool, allow_exa_tools: bool) State {
        return .{ .allocator = allocator, .tool_mode = tool_mode, .is_continuation = is_continuation, .allow_exa_tools = allow_exa_tools };
    }

    pub fn deinit(self: *State) void {
        self.output.deinit(self.allocator);
        if (self.result) |*value| value.deinit(self.allocator);
        if (self.tool_call_id) |v| self.allocator.free(v);
        if (self.tool_call_name) |v| self.allocator.free(v);
        self.tool_call_arguments.deinit(self.allocator);
        if (self.preamble) |v| self.allocator.free(v);
    }

    pub fn sink(self: *State) sse.Sink {
        return .{ .context = self, .event_fn = consumeFromSink };
    }

    fn consumeFromSink(context: *anyopaque, event: sse.Event) anyerror!void {
        const self: *State = @ptrCast(@alignCast(context));
        return self.consume(event);
    }

    fn isAllowedToolName(self: *const State, name: []const u8) bool {
        const kind = tool_call.ToolKind.fromName(name) orelse return false;
        if (kind.isExaTool()) return self.allow_exa_tools;
        return true;
    }

    pub fn consume(self: *State, event: sse.Event) Error!void {
        if (!std.mem.eql(u8, event.name, "message")) return error.MalformedChunk;
        if (std.mem.eql(u8, event.data, "[DONE]")) {
            if (self.saw_done) return error.DuplicateTerminal;
            self.saw_done = true;
            if (self.saw_refusal or self.incomplete or !self.saw_chunk) return;

            if (self.saw_tool_calls_finish or self.saw_tool_call) {
                if (!self.saw_tool_calls_finish or !self.saw_tool_call_type or self.tool_call_id == null or self.tool_call_name == null or self.tool_call_arguments.items.len == 0) return error.MalformedChunk;
                const tool_kind = tool_call.ToolKind.fromName(self.tool_call_name.?) orelse return error.InvalidToolName;

                const call_id_owned = try self.allocator.dupe(u8, self.tool_call_id.?);
                errdefer self.allocator.free(call_id_owned);
                const tool_name_owned = try self.allocator.dupe(u8, self.tool_call_name.?);
                errdefer self.allocator.free(tool_name_owned);

                var preamble: ?[]u8 = null;
                if (self.output.items.len > 0 and self.preamble == null) {
                    preamble = try self.allocator.dupe(u8, self.output.items);
                } else if (self.preamble) |p| {
                    preamble = p;
                    self.preamble = null;
                }
                errdefer if (preamble) |p| self.allocator.free(p);

                switch (tool_kind) {
                    .run_server_command => {
                        var parsed_args = tool_call.parseArguments(self.allocator, self.tool_call_arguments.items) catch |err| return switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            error.LimitExceeded => error.OutputTooLarge,
                            else => error.OutputInvalid,
                        };
                        errdefer parsed_args.deinit(self.allocator);
                        self.result = .{
                            .kind = .command,
                            .message = null,
                            .command = parsed_args.command,
                            .question = null,
                            .explanation = parsed_args.explanation,
                            .model_destructive = parsed_args.model_destructive,
                            .local_destructive = parsed_args.local_destructive,
                            .needs_sudo = parsed_args.needs_sudo,
                            .tool_mode = .native_function,
                            .provider_call_id = call_id_owned,
                            .tool_name = tool_name_owned,
                            .preamble = preamble,
                        };
                    },
                    .search_web_docs => {
                        var parsed_args = tool_call.parseSearchWebDocsArguments(self.allocator, self.tool_call_arguments.items) catch |err| return switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            error.LimitExceeded => error.OutputTooLarge,
                            else => error.OutputInvalid,
                        };
                        defer parsed_args.deinit(self.allocator);
                        const explanation = try self.allocator.dupe(u8, parsed_args.objective);
                        errdefer self.allocator.free(explanation);
                        const raw_args = try self.allocator.dupe(u8, self.tool_call_arguments.items);
                        errdefer self.allocator.free(raw_args);
                        self.result = .{
                            .kind = .web_search,
                            .message = null,
                            .command = null,
                            .question = null,
                            .explanation = explanation,
                            .model_destructive = false,
                            .local_destructive = false,
                            .needs_sudo = false,
                            .tool_mode = .native_function,
                            .provider_call_id = call_id_owned,
                            .tool_name = tool_name_owned,
                            .preamble = preamble,
                            .tool_arguments_json = raw_args,
                        };
                    },
                    .fetch_web_page => {
                        var parsed_args = tool_call.parseFetchWebPageArguments(self.allocator, self.tool_call_arguments.items) catch |err| return switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            error.LimitExceeded => error.OutputTooLarge,
                            else => error.OutputInvalid,
                        };
                        defer parsed_args.deinit(self.allocator);
                        const explanation = try self.allocator.dupe(u8, parsed_args.objective);
                        errdefer self.allocator.free(explanation);
                        const raw_args = try self.allocator.dupe(u8, self.tool_call_arguments.items);
                        errdefer self.allocator.free(raw_args);
                        self.result = .{
                            .kind = .web_fetch,
                            .message = null,
                            .command = null,
                            .question = null,
                            .explanation = explanation,
                            .model_destructive = false,
                            .local_destructive = false,
                            .needs_sudo = false,
                            .tool_mode = .native_function,
                            .provider_call_id = call_id_owned,
                            .tool_name = tool_name_owned,
                            .preamble = preamble,
                            .tool_arguments_json = raw_args,
                        };
                    },
                }
                return;
            }

            if (!self.saw_stop or self.output.items.len == 0) return;

            if (self.tool_mode == .structured_result) {
                self.result = proposal.parse(self.allocator, self.output.items) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.LimitExceeded => error.OutputTooLarge,
                    else => error.OutputInvalid,
                };
            } else {
                const msg = self.allocator.dupe(u8, self.output.items) catch return error.OutOfMemory;
                errdefer self.allocator.free(msg);
                const exp = self.allocator.dupe(u8, self.output.items) catch return error.OutOfMemory;
                self.result = .{
                    .kind = .message,
                    .message = msg,
                    .command = null,
                    .question = null,
                    .explanation = exp,
                    .model_destructive = false,
                    .local_destructive = false,
                    .needs_sudo = false,
                    .tool_mode = .native_function,
                };
            }
            return;
        }

        if (self.saw_done) return error.DuplicateTerminal;
        var parsed = std.json.parseFromSlice(Chunk, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
        defer parsed.deinit();
        if (parsed.value.id.len == 0 or parsed.value.choices.len != 1 or parsed.value.choices[0].index != 0) return error.MultipleChoices;
        self.saw_chunk = true;
        const choice = parsed.value.choices[0];

        if (choice.delta.function_call != null) return error.ToolCallRejected;

        if (choice.delta.tool_calls) |tool_calls_arr| {
            if (self.tool_mode == .structured_result or self.is_continuation) return error.ToolCallRejected;
            if (tool_calls_arr.len != 1) return error.ToolCallRejected;
            for (tool_calls_arr) |tc| {
                if (tc.index != 0) return error.ToolCallRejected;
                if (tc.type) |tool_type| {
                    if (!std.mem.eql(u8, tool_type, "function")) return error.ToolCallRejected;
                    self.saw_tool_call_type = true;
                }
                if (tc.id) |cid| {
                    if (!validText(cid, 128)) return error.MalformedChunk;
                    if (self.tool_call_id == null) {
                        self.tool_call_id = try self.allocator.dupe(u8, cid);
                    } else if (!std.mem.eql(u8, self.tool_call_id.?, cid)) {
                        return error.InconsistentItem;
                    }
                }
                if (tc.function) |func| {
                    if (func.name) |fname| {
                        if (!validText(fname, 64)) return error.InvalidToolName;
                        if (!self.isAllowedToolName(fname)) return error.InvalidToolName;
                        if (self.tool_call_name == null) {
                            self.tool_call_name = try self.allocator.dupe(u8, fname);
                        } else if (!std.mem.eql(u8, self.tool_call_name.?, fname)) {
                            return error.InconsistentItem;
                        }
                    }
                    if (func.arguments) |args| {
                        if (!std.unicode.utf8ValidateSlice(args) or std.mem.indexOfScalar(u8, args, 0) != null or self.tool_call_arguments.items.len + args.len > types.max_structured_output_bytes) return error.OutputTooLarge;
                        try self.tool_call_arguments.appendSlice(self.allocator, args);
                    }
                }
                self.saw_tool_call = true;
            }
        }

        if (choice.delta.role) |role| {
            if (!std.mem.eql(u8, role, "assistant")) return error.MalformedChunk;
        }
        if (choice.delta.refusal) |refusal| {
            if (refusal.len > 0) self.saw_refusal = true;
        }
        if (choice.delta.content) |content| {
            if (self.saw_tool_call) return error.MalformedChunk;
            if (!std.unicode.utf8ValidateSlice(content) or self.output.items.len + content.len > types.max_structured_output_bytes) return error.OutputTooLarge;
            self.output.appendSlice(self.allocator, content) catch return error.OutOfMemory;
        }
        if (choice.finish_reason) |reason| {
            if (self.saw_stop or self.saw_tool_calls_finish or self.incomplete) return error.DuplicateTerminal;
            if (std.mem.eql(u8, reason, "tool_calls")) {
                if (!self.saw_tool_call) return error.MalformedChunk;
                self.saw_tool_calls_finish = true;
            } else if (std.mem.eql(u8, reason, "stop")) {
                self.saw_stop = true;
            } else {
                self.incomplete = true;
            }
        }
    }

    pub fn finish(self: *State) Error!void {
        if (!self.saw_done) return error.MissingTerminal;
        if (self.saw_refusal) return error.Refused;
        if (self.incomplete or (!self.saw_stop and !self.saw_tool_calls_finish)) return error.Incomplete;
        if (self.result == null) return error.OutputInvalid;
    }

    pub fn continuationJson(self: *State) Error![]u8 {
        if (self.result == null) return error.OutputInvalid;
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();

        if (self.saw_tool_call) {
            const called_name = self.result.?.tool_name orelse tool_call.tool_name;
            output.writer.writeAll("[{\"role\":\"assistant\",\"content\":") catch return error.OutOfMemory;
            if (self.result.?.preamble) |p| {
                std.json.Stringify.value(p, .{}, &output.writer) catch return error.OutOfMemory;
            } else {
                output.writer.writeAll("null") catch return error.OutOfMemory;
            }
            output.writer.writeAll(",\"tool_calls\":[{\"id\":") catch return error.OutOfMemory;
            std.json.Stringify.value(self.result.?.provider_call_id orelse "", .{}, &output.writer) catch return error.OutOfMemory;
            output.writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":") catch return error.OutOfMemory;
            std.json.Stringify.value(called_name, .{}, &output.writer) catch return error.OutOfMemory;
            output.writer.writeAll(",\"arguments\":") catch return error.OutOfMemory;
            std.json.Stringify.value(self.tool_call_arguments.items, .{}, &output.writer) catch return error.OutOfMemory;
            output.writer.writeAll("}}]}]") catch return error.OutOfMemory;
        } else {
            output.writer.writeAll("[{\"role\":\"assistant\",\"content\":") catch return error.OutOfMemory;
            std.json.Stringify.value(self.output.items, .{}, &output.writer) catch return error.OutOfMemory;
            output.writer.writeAll("}]") catch return error.OutOfMemory;
        }

        if (output.writer.buffered().len > types.max_continuation_bytes) return error.OutputTooLarge;
        return output.toOwnedSlice() catch return error.OutOfMemory;
    }
};

test "Chat request supports Exa tools when enabled and parses fetch_web_page" {
    const req = try buildRequestWithTools(std.testing.allocator, "qwen3", .system, null, "Help.", "Check CVE.", "[]", .native_function, true);
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"search_web_docs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"fetch_web_page\"") != null);

    const stream =
        "data: {\"id\":\"chat_exa\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_fetch_1\",\"type\":\"function\",\"function\":{\"name\":\"fetch_web_page\",\"arguments\":\"{\\\"urls\\\":[\\\"https://ubuntu.com/security/notices/USN-7000-1\\\"],\\\"objective\\\":\\\"Check fixed version\\\",\\\"max_age_hours\\\":null}\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"chat_exa\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var adapter = State.initWithOptions(std.testing.allocator, .native_function, false, true);
    defer adapter.deinit();
    var parser = sse.Parser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.feed(stream, adapter.sink());
    try parser.finish();
    try adapter.finish();

    try std.testing.expectEqual(proposal.Kind.web_fetch, adapter.result.?.kind);
    try std.testing.expectEqualStrings("fetch_web_page", adapter.result.?.tool_name.?);
    try std.testing.expectEqualStrings("Check fixed version", adapter.result.?.explanation);
}
