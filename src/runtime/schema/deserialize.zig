//! Materialize checked table views as native values backed by a single owned arena.
const std = @import("std");
const field_access = @import("field_access.zig");
const Verifier = @import("../Verifier.zig");
const errors = @import("../errors.zig");
const Kind = @import("../schema.zig").Kind;
const Table = @import("../table_view.zig").TableView(.read_only);

pub const Error = errors.AccessError || std.mem.Allocator.Error || error{ DepthLimit, WorkLimit };
const limits: Verifier.Options = .{};

pub fn Owned(comptime Native: type) type {
    return struct {
        value: Native,
        arena: std.heap.ArenaAllocator,

        /// Release the materialization and invalidate all references in value.
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub fn materialize(
    comptime Native: type,
    comptime Schema: type,
    view: Schema.View,
    allocator: std.mem.Allocator,
) Error!Owned(Native) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var decoder: Decoder = .{ .allocator = arena.allocator() };
    const value = try decoder.table(Native, Schema, view, limits.max_depth);
    return .{ .value = value, .arena = arena };
}

const Decoder = struct {
    allocator: std.mem.Allocator,
    remaining: usize = limits.max_work,

    fn charge(self: *Decoder, count: usize, comptime stride: usize) Error!void {
        const size = @max(1, stride);
        if (count > self.remaining / size) return error.WorkLimit;
        self.remaining -= count * size;
    }

    fn table(
        self: *Decoder,
        comptime Native: type,
        comptime Schema: type,
        source: anytype,
        depth: usize,
    ) Error!Native {
        if (depth == 0) return error.DepthLimit;
        const names = @typeInfo(Native).@"struct".field_names;
        try self.charge(1, @sizeOf(Native) + names.len);
        var result: Native = undefined;
        inline for (names) |name| {
            const Descriptor = @field(Schema.fields, name);
            const view = if (@TypeOf(source) == Table)
                try field_access.read(Descriptor, .read_only, source)
            else
                @field(source, name);
            @field(result, name) = try self.fieldValue(
                Descriptor.Value,
                Descriptor.kind,
                view,
                depth - 1,
            );
        }
        return result;
    }

    fn fieldValue(
        self: *Decoder,
        comptime Native: type,
        comptime kind: Kind,
        view: anytype,
        depth: usize,
    ) Error!Native {
        const present = if (@typeInfo(@TypeOf(view)) == .optional)
            view orelse return null
        else
            view;
        return switch (kind) {
            .scalar => present,
            .string => try self.copyString(present),
            .structure => try present.read(),
            .table => |Child| try self.child(Child, present, depth),
            .union_value => |Union| try self.unionValue(Union, present, depth),
            .union_vector => |Union| try self.items(
                Union.Value,
                .{ .union_value = Union },
                present,
                depth,
            ),
            .vector => |Codec| try self.items(std.meta.Elem(Native), switch (Codec.kind) {
                .scalar => .{ .scalar = Codec.Value },
                .string => .string,
                .structure => .{ .structure = Codec.Layout },
                .table => .{ .table = Codec.Schema },
            }, present, depth),
        };
    }

    fn items(
        self: *Decoder,
        comptime Element: type,
        comptime kind: Kind,
        view: anytype,
        depth: usize,
    ) Error![]const Element {
        try self.charge(view.element_count, @sizeOf(Element));
        const result = try self.allocator.alloc(Element, view.element_count);
        for (result, 0..) |*element, index| {
            element.* = try self.fieldValue(Element, kind, try view.get(index), depth);
        }
        return result;
    }

    fn child(self: *Decoder, comptime Child: type, view: Table, depth: usize) Error!*const Child {
        const value = try self.table(Child, Child.Schema, view, depth);
        const result = try self.allocator.create(Child);
        result.* = value;
        return result;
    }

    fn copyString(self: *Decoder, bytes: []const u8) Error![]const u8 {
        try self.charge(bytes.len, 1);
        return self.allocator.dupe(u8, bytes);
    }

    fn unionValue(
        self: *Decoder,
        comptime Union: type,
        view: anytype,
        depth: usize,
    ) Error!Union.Value {
        return switch (view) {
            inline else => |payload, tag| @unionInit(
                Union.Value,
                @tagName(tag),
                switch (@field(Union.variants, @tagName(tag))) {
                    .none => {},
                    .string => try self.copyString(payload),
                    .structure => try payload.read(),
                    .table => |Child| try self.child(Child, payload, depth),
                },
            ),
        };
    }
};
