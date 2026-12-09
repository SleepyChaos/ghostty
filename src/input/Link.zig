//! A link is a clickable element that can be used to trigger some action.
//! A link is NOT just a URL that opens in a browser. A link is any generic
//! regular expression match over terminal text that can trigger various
//! action types.
const Link = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const Mods = @import("key.zig").Mods;

/// The regular expression that will be used to match the link. Ownership
/// of this memory is up to the caller. The link will never free this memory.
regex: []const u8,

/// The action that will be triggered when the link is clicked.
action: Action,

/// The situations in which the link will be highlighted. A link is only
/// clickable by the mouse when it is highlighted, so this also controls
/// when the link is clickable.
highlight: Highlight,

pub const Action = union(enum) {
    /// Open the full matched value using the default open program.
    /// For example, on macOS this is "open" and on Linux this is "xdg-open".
    open: void,

    /// Open the OSC8 hyperlink under the mouse position. _-prefixed means
    /// this can't be user-specified, it's only used internally.
    _open_osc8: void,
};

pub const Highlight = union(enum) {
    /// Always highlight the link.
    always: void,

    /// Only highlight the link when the mouse is hovering over it.
    hover: void,

    /// Highlight anytime the given mods are pressed, either when
    /// hovering or always. For always, all links will be highlighted
    /// when the mods are pressed regardless of if the mouse is hovering
    /// over them.
    ///
    /// Note that if "shift" is specified here, this will NEVER match in
    /// TUI programs that capture mouse events. "Shift" with mouse capture
    /// escapes the mouse capture but strips the "shift" so it can't be
    /// detected.
    always_mods: Mods,
    hover_mods: Mods,
};

/// Returns a new oni.Regex that can be used to match the link.
pub fn oniRegex(self: *const Link) !oni.Regex {
    return try oni.Regex.init(
        self.regex,
        .{},
        oni.Encoding.utf8,
        oni.Syntax.default,
        null,
    );
}

/// Deep clone the link.
pub fn clone(self: *const Link, alloc: Allocator) Allocator.Error!Link {
    return .{
        .regex = try alloc.dupe(u8, self.regex),
        .action = self.action,
        .highlight = self.highlight,
    };
}

/// Check if two links are equal.
pub fn equal(self: *const Link, other: *const Link) bool {
    return std.meta.eql(self.action, other.action) and
        std.meta.eql(self.highlight, other.highlight) and
        std.mem.eql(u8, self.regex, other.regex);
}

/// Returns true if input starts with an explicit URI scheme.
pub fn hasExplicitScheme(input: []const u8) bool {
    if (std.mem.indexOf(u8, input, "://") != null) return true;
    const colon_schemes = [_][]const u8{
        "mailto:",
        "file:",
        "ssh:",
        "tel:",
        "magnet:",
        "news:",
    };
    for (colon_schemes) |scheme| {
        if (std.ascii.startsWithIgnoreCase(input, scheme)) return true;
    }
    return false;
}

fn trailingLocationColon(s: []const u8) ?usize {
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    if (colon == 0) return null;

    const digits = s[colon + 1 ..];
    if (digits.len == 0 or digits[0] < '1' or digits[0] > '9') return null;
    for (digits[1..]) |c| {
        if (c < '0' or c > '9') return null;
    }
    return colon;
}

/// Strips a single trailing `:<positive_int>` location segment, returning the
/// prefix slice, or `null` if none is present or the input has an explicit URI scheme.
pub fn stripLocationOnce(input: []const u8) ?[]const u8 {
    if (hasExplicitScheme(input)) return null;

    const colon = trailingLocationColon(input) orelse return null;
    return input[0..colon];
}

/// Strips a trailing `:line` or `:line:col` location suffix, returning the
/// base path slice, or `null` if none is present.
pub fn stripPathLocation(input: []const u8) ?[]const u8 {
    const once = stripLocationOnce(input) orelse return null;
    return stripLocationOnce(once) orelse once;
}

/// Returns `abs_path` as-is if it exists on disk; otherwise peels up to two
/// trailing `:<positive_int>` location segments one at a time and returns the
/// first existing base path slice, or `abs_path` if none exists.
pub fn resolveExistingPath(io: std.Io, abs_path: []const u8) []const u8 {
    if (std.Io.Dir.accessAbsolute(io, abs_path, .{})) |_| {
        return abs_path;
    } else |_| {}

    var candidate = abs_path;
    for (0..2) |_| {
        candidate = stripLocationOnce(candidate) orelse break;
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {}
    }

    return abs_path;
}

/// Returns true if input is a bare `filename:line[:col]` with no path separators.
pub fn isBareFilenameLocation(input: []const u8) bool {
    const base = stripPathLocation(input) orelse return false;
    return std.mem.indexOfAny(u8, base, "/\\") == null;
}

test "stripPathLocation and isBareFilenameLocation" {
    const testing = std.testing;

    try testing.expectEqualStrings("Makefile:12", stripLocationOnce("Makefile:12:3").?);
    try testing.expectEqualStrings("Makefile", stripLocationOnce("Makefile:12").?);
    try testing.expect(stripLocationOnce("Makefile") == null);

    try testing.expectEqualStrings("README", stripPathLocation("README:20").?);
    try testing.expect(isBareFilenameLocation("README:20"));

    try testing.expectEqualStrings("Makefile", stripPathLocation("Makefile:12:3").?);
    try testing.expect(isBareFilenameLocation("Makefile:12:3"));

    try testing.expectEqualStrings("src/main.rs", stripPathLocation("src/main.rs:42:10").?);
    try testing.expect(!isBareFilenameLocation("src/main.rs:42:10"));

    try testing.expect(stripPathLocation("src/main.rs") == null);
    try testing.expect(stripPathLocation("http://localhost:8080") == null);
    try testing.expect(!isBareFilenameLocation("http://localhost:8080"));
    try testing.expect(!isBareFilenameLocation("tel:18005551234"));
}

test "resolveExistingPath prefers single peel when file with colon exists" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const u8{ "README", "Makefile", "Makefile:12" }) |name| {
        const f = try tmp.dir.createFile(io, name, .{});
        f.close(io);
    }

    const pwd_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(pwd_path);

    {
        const input_path = try std.fmt.allocPrint(alloc, "{s}/Makefile:12:3", .{pwd_path});
        defer alloc.free(input_path);
        const expected = try std.fmt.allocPrint(alloc, "{s}/Makefile:12", .{pwd_path});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, resolveExistingPath(io, input_path));
    }
    {
        const input_path = try std.fmt.allocPrint(alloc, "{s}/README:20:5", .{pwd_path});
        defer alloc.free(input_path);
        const expected = try std.fmt.allocPrint(alloc, "{s}/README", .{pwd_path});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, resolveExistingPath(io, input_path));
    }
    {
        const input_path = try std.fmt.allocPrint(alloc, "{s}/MISSING:10", .{pwd_path});
        defer alloc.free(input_path);
        try testing.expectEqualStrings(input_path, resolveExistingPath(io, input_path));
    }
}
