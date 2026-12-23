//! Text that has to survive JSON, forms and URLs.

const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const http_text = varuna.net.http_text;

test "a form field comes back as it was written" {
    const Field = struct {
        name: []const u8,
        value: []const u8,
    };
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const names = try tc.draw(gen.lists(inputs.Text{ .max = 20 }, .{ .max_size = 6 }));
            const fields = inputs.oom(tc.allocator().alloc(Field, names.len));
            for (fields, names) |*field, name| field.* = .{ .name = name, .value = try tc.draw(inputs.Text{ .max = 60 }) };
            // A body that starts like this is a .torrent file, whatever the type says.
            if (fields.len > 0) try tc.assume(!isTorrent(fields[0].name));
            try harness.call(tc, 1 << 16, comesBack, .{ tc, fields });
        }
        fn isTorrent(name: []const u8) bool {
            return name.len > 1 and name[0] == 'd' and std.ascii.isDigit(name[1]);
        }
        fn comesBack(a: Allocator, tc: *TestCase, fields: []const Field) !void {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var form: http_text.FormWriter = .{ .w = &out.writer };
            for (fields) |field| try form.field(field.name, field.value);
            var params = try varuna.rpc.params.Params.parse(a, .{
                .method = "POST",
                .path = "/",
                .body = out.written(),
                .content_type = "application/x-www-form-urlencoded",
            });
            defer params.deinit();
            for (fields, 0..) |field, i| {
                // The first field with a name counts.
                for (fields[0..i]) |earlier| {
                    if (std.mem.eql(u8, earlier.name, field.name)) break;
                } else {
                    const value = params.get(field.name) orelse return tc.fail("the field is lost", .{});
                    try tc.expectEqualSlices(u8, field.value, value);
                }
            }
        }
    }.property);
}

test "JSON text is valid JSON, and valid UTF-8 comes back" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 16, comesBack, .{ tc, try tc.draw(inputs.Text{}) });
        }
        fn comesBack(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const json = try varuna.rpc.json_body.alloc(a, .{ .name = varuna.rpc.json_body.text(text) });
            defer a.free(json);
            const parsed = try std.json.parseFromSlice(struct { name: []const u8 }, a, json, .{});
            defer parsed.deinit();
            if (std.unicode.utf8ValidateSlice(text)) try tc.expectEqualSlices(u8, text, parsed.value.name);
        }
    }.property);
}
