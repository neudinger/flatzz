const std = @import("std");

pub fn toJson(self: anytype, options: anytype) if (@hasField(@TypeOf(options), "allocator"))
    std.mem.Allocator.Error![]u8
else
    std.json.Formatter(switch (@typeInfo(@TypeOf(self))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(self),
    }) {
    const formatting: std.json.Stringify.Options =
        if (@hasField(@TypeOf(options), "stringify_options")) options.stringify_options else .{};
    if (comptime @hasField(@TypeOf(options), "allocator"))
        return std.json.Stringify.valueAlloc(options.allocator, self, formatting);
    return std.json.fmt(if (@typeInfo(@TypeOf(self)) == .pointer) self.* else self, formatting);
}
