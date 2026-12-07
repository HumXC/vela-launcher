const std = @import("std");
const credentials = @import("credentials.zig");

const prefix = "microsoft-token-";
const suffix = ".enc";
pub const Leaf = [prefix.len + @sizeOf(credentials.Reference) + suffix.len]u8;

pub fn filename(reference: []const u8) error{InvalidReference}!Leaf {
    if (!credentials.validateReference(reference)) return error.InvalidReference;
    return prefix.* ++ reference[0..32].* ++ suffix.*;
}

pub fn validFilename(name: []const u8) bool {
    return name.len == @sizeOf(Leaf) and std.mem.startsWith(u8, name, prefix) and
        std.mem.endsWith(u8, name, suffix) and credentials.validateReference(name[prefix.len..][0..32]);
}
