//! OpenAI Responses request builder and typed streaming adapter.
//!
//! Supports `run_server_command` and optional Phase 2 Exa reviewed tool
//! proposals (`search_web_docs`, `fetch_web_page`) in `.native_function` mode.

const std = @import("std");
const types = @import("types.zig");
const proposal = @import("proposal.zig");
const tool_call = @import("tool_call.zig");
const sse = @import("sse.zig");

pub const endpoint_suffix = "/responses";

pub const Error = error{
    InvalidInput,
    RequestTooLarge,
    InvalidJson,
    InvalidToolName,
    MalformedKnownEvent,
    InconsistentItem,
    ToolCallRejected,
    DuplicateTerminal,
    MissingTerminal,
    MissingStructuredOutput,
    MultipleStructuredOutputs,
    Refused,
    Incomplete,
    ProviderFailed,
    OutputInvalid,
    OutputTooLarge,
    OutOfMemory,
};

pub const Terminal = enum { none, completed, refused, incomplete, failed };
const NativeToolChoice = enum { auto, force };

pub fn buildRequest(allocator: std.mem.Allocator, model: []const u8, instructions: []const u8, user_text: []const u8) Error![]u8 {
    return buildRequestWithMode(allocator, model, instructions, user_text, "[]", .structured_result);
}

pub fn buildRequestWithContinuation(allocator: std.mem.Allocator, model: []const u8, instructions: []const u8, user_text: []const u8, continuation_json: []const u8) Error![]u8 {
    return buildRequestWithMode(allocator, model, instructions, user_text, continuation_json, .structured_result);
}

pub fn buildRequestWithMode(allocator: std.mem.Allocator, model: []const u8, instructions: []const u8, user_text: []const u8, continuation_json: []const u8, mode: types.ToolMode) Error![]u8 {
    return buildRequestWithOptions(allocator, model, instructions, user_text, continuation_json, mode, .auto, false);
}

pub fn buildRequestWithTools(allocator: std.mem.Allocator, model: []const u8, instructions: []const u8, user_text: []const u8, continuation_json: []const u8, mode: types.ToolMode, include_exa_tools: bool) Error![]u8 {
    return buildRequestWithOptions(allocator, model, instructions, user_text, continuation_json, mode, .auto, include_exa_tools);
}

pub fn buildCapabilityTestRequest(allocator: std.mem.Allocator, model: []const u8, instructions: []const u8, user_text: []const u8) Error![]u8 {
    return buildRequestWithOptions(allocator, model, instructions, user_text, "[]", .native_function, .force, false);
}

fn buildRequestWithOptions(
    allocator: std.mem.Allocator,
    model: []const u8,
    instructions: []const u8,
    user_text: []const u8,
    continuation_json: []const u8,
    mode: types.ToolMode,
    native_choice: NativeToolChoice,
    include_exa_tools: bool,
) Error![]u8 {
    if (!validText(model, 256) or !validText(instructions, types.max_message_bytes) or !validText(user_text, types.max_request_body_bytes)) return error.InvalidInput;
    if (continuation_json.len > types.max_continuation_bytes) return error.RequestTooLarge;
    var continuation = std.json.parseFromSlice(std.json.Value, allocator, continuation_json, .{}) catch return error.InvalidInput;
    defer continuation.deinit();
    if (continuation.value != .array) return error.InvalidInput;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    writer.writeAll("{\"model\":") catch return error.OutOfMemory;
    std.json.Stringify.value(model, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"stream\":true,\"store\":false,\"background\":false,\"include\":[\"reasoning.encrypted_content\"],\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":") catch return error.OutOfMemory;
    std.json.Stringify.value(instructions, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}]}") catch return error.OutOfMemory;

    for (continuation.value.array.items) |item| {
        writer.writeAll(",") catch return error.OutOfMemory;
        std.json.Stringify.value(item, .{}, writer) catch return error.OutOfMemory;
    }

    writer.writeAll(",{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":") catch return error.OutOfMemory;
    std.json.Stringify.value(user_text, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}]}]") catch return error.OutOfMemory;

    switch (mode) {
        .structured_result => {
            writer.writeAll(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":") catch return error.OutOfMemory;
            std.json.Stringify.value(proposal.schema_name, .{}, writer) catch return error.OutOfMemory;
            writer.writeAll(",\"strict\":true,\"schema\":") catch return error.OutOfMemory;
            writer.writeAll(proposal.strict_schema_json) catch return error.OutOfMemory;
            writer.writeAll("}}}") catch return error.OutOfMemory;
        },
        .native_function => {
            writer.writeAll(",\"tools\":[") catch return error.OutOfMemory;
            if (include_exa_tools and native_choice == .auto) {
                writer.writeAll(tool_call.responses_all_tools_json) catch return error.OutOfMemory;
            } else {
                writer.writeAll(tool_call.responses_tool_json) catch return error.OutOfMemory;
            }
            writer.writeAll("],\"tool_choice\":") catch return error.OutOfMemory;
            switch (native_choice) {
                .auto => writer.writeAll("\"auto\"") catch return error.OutOfMemory,
                .force => writer.writeAll("{\"type\":\"function\",\"name\":\"run_server_command\"}") catch return error.OutOfMemory,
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
    instructions: []const u8,
    continuation_json: []const u8,
    call_id: []const u8,
    output: []const u8,
) Error![]u8 {
    return buildContinuationRequestWithTools(allocator, model, instructions, continuation_json, call_id, output, false);
}

pub fn buildContinuationRequestWithTools(
    allocator: std.mem.Allocator,
    model: []const u8,
    instructions: []const u8,
    continuation_json: []const u8,
    call_id: []const u8,
    output: []const u8,
    include_exa_tools: bool,
) Error![]u8 {
    if (!validText(model, 256) or !validText(instructions, types.max_message_bytes) or !validText(call_id, 128)) return error.InvalidInput;
    if (continuation_json.len > types.max_continuation_bytes or output.len > types.max_structured_output_bytes) return error.RequestTooLarge;

    var continuation = std.json.parseFromSlice(std.json.Value, allocator, continuation_json, .{}) catch return error.InvalidInput;
    defer continuation.deinit();
    if (continuation.value != .array) return error.InvalidInput;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    writer.writeAll("{\"model\":") catch return error.OutOfMemory;
    std.json.Stringify.value(model, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"stream\":true,\"store\":false,\"background\":false,\"include\":[\"reasoning.encrypted_content\"],\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":") catch return error.OutOfMemory;
    std.json.Stringify.value(instructions, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}]}") catch return error.OutOfMemory;

    for (continuation.value.array.items) |item| {
        writer.writeAll(",") catch return error.OutOfMemory;
        std.json.Stringify.value(item, .{}, writer) catch return error.OutOfMemory;
    }

    writer.writeAll(",{\"type\":\"function_call_output\",\"call_id\":") catch return error.OutOfMemory;
    std.json.Stringify.value(call_id, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"output\":") catch return error.OutOfMemory;
    std.json.Stringify.value(output, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll("}],\"tools\":[") catch return error.OutOfMemory;
    if (include_exa_tools) {
        writer.writeAll(tool_call.responses_all_tools_json) catch return error.OutOfMemory;
    } else {
        writer.writeAll(tool_call.responses_tool_json) catch return error.OutOfMemory;
    }
    writer.writeAll("],\"tool_choice\":\"none\",\"parallel_tool_calls\":false}") catch return error.OutOfMemory;

    if (writer.buffered().len > types.max_request_body_bytes) return error.RequestTooLarge;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn validText(value: []const u8, max: usize) bool {
    return value.len > 0 and value.len <= max and std.unicode.utf8ValidateSlice(value) and std.mem.indexOfScalar(u8, value, 0) == null;
}

const Item = struct {
    id: []const u8,
    type: []const u8,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const ItemEvent = struct {
    type: []const u8,
    item: Item,
};

const TextDelta = struct {
    type: []const u8,
    delta: []const u8,
};

const TextDone = struct {
    type: []const u8,
    text: []const u8,
};

const FunctionArgsDelta = struct {
    type: []const u8,
    item_id: []const u8,
    delta: []const u8,
};

const FunctionArgsDone = struct {
    type: []const u8,
    item_id: []const u8,
    arguments: []const u8,
};

const Envelope = struct { type: []const u8 };

const ItemIdentity = struct {
    id: []u8,
    kind: []u8,
    done: bool = false,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    tool_mode: types.ToolMode = .structured_result,
    is_continuation: bool = false,
    allow_exa_tools: bool = false,
    output: std.ArrayList(u8) = .empty,
    items: std.ArrayList(ItemIdentity) = .empty,
    continuation_items: std.ArrayList([]u8) = .empty,
    continuation_bytes: usize = 0,
    terminal: Terminal = .none,
    created: bool = false,
    text_done_count: usize = 0,
    message_count: usize = 0,
    saw_refusal: bool = false,
    result: ?proposal.Validated = null,

    function_call_count: usize = 0,
    active_function_call_id: ?[]u8 = null,
    active_function_call_name: ?[]u8 = null,
    active_function_call_call_id: ?[]u8 = null,
    function_call_arguments: std.ArrayList(u8) = .empty,
    function_call_arguments_done: bool = false,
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
        for (self.items.items) |item| {
            self.allocator.free(item.id);
            self.allocator.free(item.kind);
        }
        self.items.deinit(self.allocator);
        for (self.continuation_items.items) |item| self.allocator.free(item);
        self.continuation_items.deinit(self.allocator);
        if (self.result) |*value| value.deinit(self.allocator);
        if (self.active_function_call_id) |v| self.allocator.free(v);
        if (self.active_function_call_name) |v| self.allocator.free(v);
        if (self.active_function_call_call_id) |v| self.allocator.free(v);
        self.function_call_arguments.deinit(self.allocator);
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
        if (std.mem.eql(u8, event.data, "[DONE]")) return;
        var envelope = std.json.parseFromSlice(Envelope, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
        defer envelope.deinit();
        const event_type = envelope.value.type;
        if (!std.mem.eql(u8, event.name, "message") and !std.mem.eql(u8, event.name, event_type)) return error.MalformedKnownEvent;

        if (std.mem.eql(u8, event_type, "response.created")) {
            if (self.created or self.terminal != .none) return error.MalformedKnownEvent;
            self.created = true;
        } else if (std.mem.eql(u8, event_type, "response.output_item.added")) {
            try self.addItem(event.data);
        } else if (std.mem.eql(u8, event_type, "response.output_item.done")) {
            try self.finishItem(event.data);
        } else if (std.mem.eql(u8, event_type, "response.function_call_arguments.delta")) {
            if (self.terminal != .none or self.saw_refusal) return error.MalformedKnownEvent;
            var parsed = std.json.parseFromSlice(FunctionArgsDelta, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
            defer parsed.deinit();
            if (self.active_function_call_id == null or !std.mem.eql(u8, self.active_function_call_id.?, parsed.value.item_id)) return error.InconsistentItem;
            if (self.function_call_arguments_done) return error.InconsistentItem;
            if (!std.unicode.utf8ValidateSlice(parsed.value.delta) or std.mem.indexOfScalar(u8, parsed.value.delta, 0) != null or self.function_call_arguments.items.len + parsed.value.delta.len > types.max_structured_output_bytes) return error.OutputTooLarge;
            self.function_call_arguments.appendSlice(self.allocator, parsed.value.delta) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, event_type, "response.function_call_arguments.done")) {
            var parsed = std.json.parseFromSlice(FunctionArgsDone, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
            defer parsed.deinit();
            if (self.active_function_call_id == null or !std.mem.eql(u8, self.active_function_call_id.?, parsed.value.item_id)) return error.InconsistentItem;
            if (self.function_call_arguments_done) return error.InconsistentItem;
            if (!std.mem.eql(u8, parsed.value.arguments, self.function_call_arguments.items)) return error.InconsistentItem;
            self.function_call_arguments_done = true;
        } else if (std.mem.eql(u8, event_type, "response.output_text.delta")) {
            if (self.terminal != .none or self.saw_refusal) return error.MalformedKnownEvent;
            var parsed = std.json.parseFromSlice(TextDelta, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
            defer parsed.deinit();
            if (!std.unicode.utf8ValidateSlice(parsed.value.delta) or self.output.items.len + parsed.value.delta.len > types.max_structured_output_bytes) return error.OutputTooLarge;
            self.output.appendSlice(self.allocator, parsed.value.delta) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, event_type, "response.output_text.done")) {
            var parsed = std.json.parseFromSlice(TextDone, self.allocator, event.data, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
            defer parsed.deinit();
            self.text_done_count += 1;
            if (self.text_done_count > 1 and self.tool_mode == .structured_result) return error.MultipleStructuredOutputs;
            if (!std.mem.eql(u8, parsed.value.text, self.output.items)) return error.InconsistentItem;
        } else if (std.mem.startsWith(u8, event_type, "response.refusal.")) {
            if (self.terminal != .none) return error.MalformedKnownEvent;
            self.saw_refusal = true;
        } else if (std.mem.eql(u8, event_type, "response.completed")) {
            try self.complete();
        } else if (std.mem.eql(u8, event_type, "response.incomplete")) {
            try self.setTerminal(.incomplete);
        } else if (std.mem.eql(u8, event_type, "response.failed") or std.mem.eql(u8, event_type, "error")) {
            try self.setTerminal(.failed);
        }
    }

    fn addItem(self: *State, bytes: []const u8) Error!void {
        var parsed = std.json.parseFromSlice(ItemEvent, self.allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
        defer parsed.deinit();
        if (!validText(parsed.value.item.id, 128) or parsed.value.item.type.len == 0) return error.MalformedKnownEvent;
        for (self.items.items) |item| if (std.mem.eql(u8, item.id, parsed.value.item.id)) return error.InconsistentItem;

        if (std.mem.eql(u8, parsed.value.item.type, "function_call")) {
            if (self.tool_mode == .structured_result or self.is_continuation) return error.ToolCallRejected;
            if (self.function_call_count > 0) return error.MultipleStructuredOutputs;
            const item_name = parsed.value.item.name orelse return error.MalformedKnownEvent;
            if (!self.isAllowedToolName(item_name)) return error.InvalidToolName;
            const call_id = parsed.value.item.call_id orelse return error.MalformedKnownEvent;
            if (!validText(call_id, 128)) return error.MalformedKnownEvent;

            self.active_function_call_id = try self.allocator.dupe(u8, parsed.value.item.id);
            self.active_function_call_name = try self.allocator.dupe(u8, item_name);
            self.active_function_call_call_id = try self.allocator.dupe(u8, call_id);
            self.function_call_count += 1;
        } else if (isToolType(parsed.value.item.type)) {
            return error.ToolCallRejected;
        } else if (std.mem.eql(u8, parsed.value.item.type, "message")) {
            if (self.function_call_count > 0) return error.MultipleStructuredOutputs;
            self.message_count += 1;
            if (self.message_count > 1 and self.tool_mode == .structured_result) return error.MultipleStructuredOutputs;
        } else if (!std.mem.eql(u8, parsed.value.item.type, "reasoning")) {
            return error.MalformedKnownEvent;
        }

        const id = self.allocator.dupe(u8, parsed.value.item.id) catch return error.OutOfMemory;
        errdefer self.allocator.free(id);
        const kind = self.allocator.dupe(u8, parsed.value.item.type) catch return error.OutOfMemory;
        self.items.append(self.allocator, .{ .id = id, .kind = kind }) catch return error.OutOfMemory;
    }

    fn finishItem(self: *State, bytes: []const u8) Error!void {
        var parsed = std.json.parseFromSlice(ItemEvent, self.allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
        defer parsed.deinit();
        for (self.items.items) |*item| {
            if (!std.mem.eql(u8, item.id, parsed.value.item.id)) continue;
            if (!std.mem.eql(u8, item.kind, parsed.value.item.type)) return error.InconsistentItem;
            if (item.done) return error.InconsistentItem;

            if (std.mem.eql(u8, item.kind, "function_call")) {
                const final_call_id = parsed.value.item.call_id orelse return error.MalformedKnownEvent;
                const final_name = parsed.value.item.name orelse return error.MalformedKnownEvent;
                const final_arguments = parsed.value.item.arguments orelse return error.MalformedKnownEvent;
                if (!validText(final_call_id, 128) or
                    self.active_function_call_call_id == null or !std.mem.eql(u8, self.active_function_call_call_id.?, final_call_id) or
                    self.active_function_call_name == null or !std.mem.eql(u8, self.active_function_call_name.?, final_name) or
                    !self.function_call_arguments_done or !std.mem.eql(u8, self.function_call_arguments.items, final_arguments)) return error.InconsistentItem;
            }

            if (std.mem.eql(u8, item.kind, "message") and self.tool_mode == .native_function and self.function_call_count == 0) {
                if (self.output.items.len > 0 and self.preamble == null) {
                    self.preamble = self.allocator.dupe(u8, self.output.items) catch return error.OutOfMemory;
                }
            }

            var document = std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MalformedKnownEvent;
            defer document.deinit();
            const object = if (document.value == .object) document.value.object else return error.MalformedKnownEvent;
            const raw_item = object.get("item") orelse return error.MalformedKnownEvent;
            var encoded: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer encoded.deinit();
            std.json.Stringify.value(raw_item, .{}, &encoded.writer) catch return error.OutOfMemory;
            if (self.continuation_bytes + encoded.writer.buffered().len > types.max_continuation_bytes) return error.OutputTooLarge;
            const owned = encoded.toOwnedSlice() catch return error.OutOfMemory;
            errdefer self.allocator.free(owned);
            self.continuation_items.append(self.allocator, owned) catch return error.OutOfMemory;
            self.continuation_bytes += owned.len;
            item.done = true;
            return;
        }
        return error.InconsistentItem;
    }

    fn complete(self: *State) Error!void {
        if (self.saw_refusal) {
            try self.setTerminal(.refused);
            return;
        }

        if (self.function_call_count == 1) {
            if (!self.created or !self.function_call_arguments_done or self.function_call_arguments.items.len == 0) return error.MissingStructuredOutput;
            for (self.items.items) |item| if (!item.done) return error.MissingStructuredOutput;
            const fn_name = self.active_function_call_name orelse return error.MissingStructuredOutput;
            const tool_kind = tool_call.ToolKind.fromName(fn_name) orelse return error.InvalidToolName;

            const provider_call_id = try self.allocator.dupe(u8, self.active_function_call_call_id orelse return error.MissingStructuredOutput);
            errdefer self.allocator.free(provider_call_id);
            const tool_name_owned = try self.allocator.dupe(u8, fn_name);
            errdefer self.allocator.free(tool_name_owned);

            switch (tool_kind) {
                .run_server_command => {
                    var parsed_args = tool_call.parseArguments(self.allocator, self.function_call_arguments.items) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.LimitExceeded => error.OutputTooLarge,
                        else => error.OutputInvalid,
                    };
                    errdefer parsed_args.deinit(self.allocator);
                    const preamble = self.preamble;
                    self.preamble = null;
                    try self.setTerminal(.completed);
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
                        .provider_call_id = provider_call_id,
                        .tool_name = tool_name_owned,
                        .preamble = preamble,
                    };
                },
                .search_web_docs => {
                    var parsed_args = tool_call.parseSearchWebDocsArguments(self.allocator, self.function_call_arguments.items) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.LimitExceeded => error.OutputTooLarge,
                        else => error.OutputInvalid,
                    };
                    defer parsed_args.deinit(self.allocator);
                    const explanation = try self.allocator.dupe(u8, parsed_args.objective);
                    errdefer self.allocator.free(explanation);
                    const raw_args = try self.allocator.dupe(u8, self.function_call_arguments.items);
                    errdefer self.allocator.free(raw_args);
                    const preamble = self.preamble;
                    self.preamble = null;
                    try self.setTerminal(.completed);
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
                        .provider_call_id = provider_call_id,
                        .tool_name = tool_name_owned,
                        .preamble = preamble,
                        .tool_arguments_json = raw_args,
                    };
                },
                .fetch_web_page => {
                    var parsed_args = tool_call.parseFetchWebPageArguments(self.allocator, self.function_call_arguments.items) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.LimitExceeded => error.OutputTooLarge,
                        else => error.OutputInvalid,
                    };
                    defer parsed_args.deinit(self.allocator);
                    const explanation = try self.allocator.dupe(u8, parsed_args.objective);
                    errdefer self.allocator.free(explanation);
                    const raw_args = try self.allocator.dupe(u8, self.function_call_arguments.items);
                    errdefer self.allocator.free(raw_args);
                    const preamble = self.preamble;
                    self.preamble = null;
                    try self.setTerminal(.completed);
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
                        .provider_call_id = provider_call_id,
                        .tool_name = tool_name_owned,
                        .preamble = preamble,
                        .tool_arguments_json = raw_args,
                    };
                },
            }
            return;
        }

        if (!self.created or self.message_count != 1 or self.text_done_count != 1 or self.output.items.len == 0) return error.MissingStructuredOutput;

        if (self.tool_mode == .structured_result) {
            var validated = proposal.parse(self.allocator, self.output.items) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.LimitExceeded => error.OutputTooLarge,
                else => error.OutputInvalid,
            };
            errdefer validated.deinit(self.allocator);
            try self.setTerminal(.completed);
            self.result = validated;
        } else {
            const msg = self.allocator.dupe(u8, self.output.items) catch return error.OutOfMemory;
            errdefer self.allocator.free(msg);
            const exp = self.allocator.dupe(u8, self.output.items) catch return error.OutOfMemory;
            try self.setTerminal(.completed);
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
    }

    fn setTerminal(self: *State, terminal: Terminal) Error!void {
        if (self.terminal != .none) return error.DuplicateTerminal;
        self.terminal = terminal;
    }

    pub fn finish(self: *State) Error!void {
        return switch (self.terminal) {
            .none => error.MissingTerminal,
            .completed => if (self.result == null) error.MissingStructuredOutput else {},
            .refused => error.Refused,
            .incomplete => error.Incomplete,
            .failed => error.ProviderFailed,
        };
    }

    pub fn continuationJson(self: *State) Error![]u8 {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();
        output.writer.writeAll("[") catch return error.OutOfMemory;
        for (self.continuation_items.items, 0..) |item, index| {
            if (index > 0) output.writer.writeAll(",") catch return error.OutOfMemory;
            output.writer.writeAll(item) catch return error.OutOfMemory;
        }
        output.writer.writeAll("]") catch return error.OutOfMemory;
        return output.toOwnedSlice() catch return error.OutOfMemory;
    }
};

fn isToolType(kind: []const u8) bool {
    const tool_types = [_][]const u8{ "shell_call", "computer_call", "mcp_call", "custom_tool_call", "local_shell_call", "web_search_call", "file_search_call", "code_interpreter_call" };
    for (tool_types) |tool| if (std.mem.eql(u8, kind, tool)) return true;
    return false;
}

test "Responses request declares strict run_server_command and optional Exa tools" {
    const body = try buildRequestWithTools(std.testing.allocator, "gpt-5", "Return one safe command.", "Inspect disk space.", "[]", .native_function, true);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"run_server_command\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"search_web_docs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"fetch_web_page\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"parallel_tool_calls\":false") != null);
}

test "Responses parses Phase 2 search_web_docs function call when Exa tools enabled" {
    const args_doc = "{\"query\":\"nginx 1.26 http2 directive\",\"objective\":\"Find replacement syntax\",\"include_domains\":[\"nginx.org\"],\"max_age_hours\":null}";
    const stream = try std.fmt.allocPrint(std.testing.allocator, "event: response.created\ndata: {{\"type\":\"response.created\"}}\n\n" ++
        "event: response.output_item.added\ndata: {{\"type\":\"response.output_item.added\",\"item\":{{\"id\":\"call_exa\",\"type\":\"function_call\",\"call_id\":\"call_exa_1\",\"name\":\"search_web_docs\"}}}}\n\n" ++
        "event: response.function_call_arguments.delta\ndata: {{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"call_exa\",\"delta\":{f}}}\n\n" ++
        "event: response.function_call_arguments.done\ndata: {{\"type\":\"response.function_call_arguments.done\",\"item_id\":\"call_exa\",\"arguments\":{f}}}\n\n" ++
        "event: response.output_item.done\ndata: {{\"type\":\"response.output_item.done\",\"item\":{{\"id\":\"call_exa\",\"type\":\"function_call\",\"call_id\":\"call_exa_1\",\"name\":\"search_web_docs\",\"arguments\":{f}}}}}\n\n" ++
        "event: response.completed\ndata: {{\"type\":\"response.completed\"}}\n\n", .{ std.json.fmt(args_doc, .{}), std.json.fmt(args_doc, .{}), std.json.fmt(args_doc, .{}) });
    defer std.testing.allocator.free(stream);

    var adapter = State.initWithOptions(std.testing.allocator, .native_function, false, true);
    defer adapter.deinit();
    var parser = sse.Parser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.feed(stream, adapter.sink());
    try parser.finish();
    try adapter.finish();

    try std.testing.expectEqual(proposal.Kind.web_search, adapter.result.?.kind);
    try std.testing.expectEqualStrings("search_web_docs", adapter.result.?.tool_name.?);
    try std.testing.expectEqualStrings("Find replacement syntax", adapter.result.?.explanation);
    try std.testing.expect(adapter.result.?.tool_arguments_json != null);
}
