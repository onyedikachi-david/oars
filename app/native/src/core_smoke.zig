const std = @import("std");

pub fn quoteInto(buffer: []u8, value: []const u8) []const u8 {
    var out: usize = 0;
    if (out >= buffer.len) return buffer[0..0];
    buffer[out] = '\'';
    out += 1;
    for (value) |ch| {
        if (ch == '\'') {
            const escaped = "'\\''";
            if (out + escaped.len + 1 > buffer.len) break;
            @memcpy(buffer[out .. out + escaped.len], escaped);
            out += escaped.len;
        } else {
            if (out + 2 > buffer.len) break;
            buffer[out] = ch;
            out += 1;
        }
    }
    if (out + 1 > buffer.len) return buffer[0..out];
    buffer[out] = '\'';
    out += 1;
    return buffer[0..out];
}

test "quoteInto wraps and escapes shell values" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("'deploy'", quoteInto(&buffer, "deploy"));
    try std.testing.expectEqualStrings("'a'\\''b'", quoteInto(&buffer, "a'b"));
    try std.testing.expectEqualStrings("''", quoteInto(&buffer, ""));
}
