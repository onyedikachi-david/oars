//! UI-agnostic AI subsystem + Exa retrieval core for Oars Native (`oars_core.ai`).
//!
//! Re-exports all provider, streaming, proposal, tool-calling, context,
//! credential, durable journal, coordinator, and Exa retrieval modules cleanly.

const std = @import("std");

pub const types = @import("types.zig");
pub const provider = @import("provider.zig");
pub const credentials = @import("credentials.zig");
pub const sse = @import("sse.zig");
pub const proposal = @import("proposal.zig");
pub const tool_call = @import("tool_call.zig");
pub const responses = @import("responses.zig");
pub const chat = @import("chat.zig");
pub const transport = @import("transport.zig");
pub const events = @import("events.zig");
pub const context = @import("context.zig");
pub const provider_test = @import("provider_test.zig");
pub const journal = @import("journal.zig");
pub const request_slots = @import("request_slots.zig");
pub const coordinator = @import("coordinator.zig");
pub const exa = @import("exa.zig");

/// Convenience bundle tying together provider metadata, Exa config, durable
/// journal, request limiters, credential facade, context cache, and registries.
pub const Subsystem = struct {
    allocator: std.mem.Allocator,
    providers: provider.Store,
    exa_config: exa.ConfigStore,
    journal_store: journal.Store,
    request_limiter: request_slots.Limiter = .{},
    exa_limiter: request_slots.Limiter = .{ .max_slots = 2 },
    credential_memory: credentials.MemoryStore = .{},
    credential_facade: credentials.Facade = .{},
    context_ops: context.Registry,
    exa_cache: exa.Cache,
    provider_tests: ?provider_test.Registry = null,
    turns: ?coordinator.Registry = null,

    pub fn init(
        allocator: std.mem.Allocator,
        provider_path: []const u8,
        exa_config_path: []const u8,
        journal_path: []const u8,
    ) Subsystem {
        return .{
            .allocator = allocator,
            .providers = .{ .allocator = allocator, .path = provider_path },
            .exa_config = .{ .allocator = allocator, .path = exa_config_path },
            .journal_store = .{ .allocator = allocator, .path = journal_path },
            .context_ops = .{ .allocator = allocator },
            .exa_cache = exa.Cache.init(allocator),
        };
    }

    pub fn installMemoryCredentials(self: *Subsystem) void {
        self.credential_facade.install(self.credential_memory.service());
    }

    pub fn startWorkers(self: *Subsystem, io: std.Io, enable_exa_tools: bool) void {
        if (self.provider_tests == null) {
            self.provider_tests = provider_test.Registry.init(self.allocator, io, &self.providers, &self.request_limiter);
        }
        if (self.turns == null) {
            var reg = coordinator.Registry.init(self.allocator, io, &self.providers, &self.journal_store, &self.request_limiter);
            if (enable_exa_tools) reg.runner = coordinator.Runner.nativeWithExaTools();
            self.turns = reg;
        }
    }

    pub fn stopWorkers(self: *Subsystem) void {
        if (self.provider_tests) |*tests| tests.deinit();
        self.provider_tests = null;
        if (self.turns) |*turns| turns.deinit();
        self.turns = null;
    }

    pub fn deinit(self: *Subsystem) void {
        self.stopWorkers();
        self.credential_facade.clear();
        self.credential_memory.deinit();
        self.exa_cache.deinit();
        self.journal_store.deinit();
        self.context_ops.deinit();
    }
};

test {
    std.testing.refAllDecls(@This());
}
