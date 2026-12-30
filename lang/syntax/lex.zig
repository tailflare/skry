//! Splits `.skry` text into tokens, one at a time from any position.

const std = @import("std");

pub const Tag = enum {
    identifier,
    number,
    string,

    /// A `///` line. Its text starts after the slashes.
    doc,

    l_brace,
    r_brace,
    l_paren,
    r_paren,
    l_bracket,
    r_bracket,
    l_angle,
    r_angle,
    comma,
    semicolon,
    colon,
    dot,
    dot_dot,

    /// `...`, for variadic functions.
    ellipsis,

    bang,
    question,
    star,
    equal,
    plus,
    minus,
    slash,
    percent,
    pipe,
    eof,
    invalid,
};

pub const Token = struct {
    tag: Tag,
    start: u32,
    end: u32,

    pub fn text(t: Token, source: []const u8) []const u8 {
        return source[t.start..t.end];
    }
};

/// The token at or after `at`, skipping space and comments.
pub fn next(source: []const u8, at: u32) Token {
    var i: usize = at;
    while (i < source.len) {
        const c = source[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
        } else if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            const doc = i + 2 < source.len and source[i + 2] == '/' and !(i + 3 < source.len and source[i + 3] == '/');
            const start = i;
            while (i < source.len and source[i] != '\n') i += 1;
            if (doc) return .{ .tag = .doc, .start = @intCast(start), .end = @intCast(i) };
        } else break;
    }
    if (i >= source.len) return .{ .tag = .eof, .start = @intCast(source.len), .end = @intCast(source.len) };

    const start = i;
    const c = source[i];
    const tag: Tag = switch (c) {
        'a'...'z', 'A'...'Z', '_' => blk: {
            while (i < source.len and isWord(source[i])) i += 1;
            break :blk .identifier;
        },
        '0'...'9' => blk: {
            // Checked later: `0x10`, `0FFh`, `12`, `1.5`, `1e3`
            while (i < source.len and isWord(source[i])) i += 1;
            if (i + 1 < source.len and source[i] == '.' and std.ascii.isDigit(source[i + 1])) {
                i += 1;
                while (i < source.len and isWord(source[i])) i += 1;
            }
            break :blk .number;
        },
        '"' => blk: {
            i += 1;
            while (i < source.len and source[i] != '"' and source[i] != '\n') : (i += 1) {
                if (source[i] == '\\') i += 1;
            }
            if (i >= source.len or source[i] != '"') break :blk .invalid;
            i += 1;
            break :blk .string;
        },
        '.' => blk: {
            i += 1;
            if (i < source.len and source[i] == '.') {
                i += 1;
                if (i < source.len and source[i] == '.') {
                    i += 1;
                    break :blk .ellipsis;
                }
                break :blk .dot_dot;
            }
            break :blk .dot;
        },
        else => blk: {
            i += 1;
            break :blk switch (c) {
                '{' => .l_brace,
                '}' => .r_brace,
                '(' => .l_paren,
                ')' => .r_paren,
                '[' => .l_bracket,
                ']' => .r_bracket,
                '<' => .l_angle,
                '>' => .r_angle,
                ',' => .comma,
                ';' => .semicolon,
                ':' => .colon,
                '!' => .bang,
                '?' => .question,
                '*' => .star,
                '=' => .equal,
                '+' => .plus,
                '-' => .minus,
                '/' => .slash,
                '%' => .percent,
                '|' => .pipe,
                else => .invalid,
            };
        },
    };
    return .{ .tag = tag, .start = @intCast(start), .end = @intCast(i) };
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub const Location = struct { line: u32, column: u32 };

/// Replaces a string's escapes. Writes to `out` if it's given, and gives the length.
pub fn unescape(text: []const u8, out: ?[]u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        var c = text[i];
        i += 1;
        if (c == '\\' and i < text.len) {
            c = switch (text[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '0' => 0,
                'x' => x: {
                    const v = std.fmt.parseInt(u8, text[i + 1 .. @min(i + 3, text.len)], 16) catch 0;
                    i += 2;
                    break :x v;
                },
                else => text[i],
            };
            i += 1;
        }
        if (out) |o| o[n] = c;
    }
    return n;
}

/// `text` without its escapes, in `a`.
pub fn unescaped(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    const out = try a.alloc(u8, unescape(text, null));
    _ = unescape(text, out);
    return out;
}

/// The line and column of byte `at`, from 1.
pub fn location(source: []const u8, at: u32) Location {
    var loc: Location = .{ .line = 1, .column = 1 };
    for (source[0..@min(at, source.len)]) |c| {
        if (c == '\n') {
            loc.line += 1;
            loc.column = 1;
        } else loc.column += 1;
    }
    return loc;
}

const tests = struct {
    test "escapes in a string's text" {
        var buf: [16]u8 = undefined;
        const n = unescape("a\\n\\x41\\\\\\q", &buf);
        try std.testing.expectEqualStrings("a\nA\\q", buf[0..n]);
    }

    fn expectTags(source: []const u8, tags: []const Tag) !void {
        var at: u32 = 0;
        for (tags) |want| {
            const t = next(source, at);
            try std.testing.expectEqual(want, t.tag);
            at = t.end;
        }
    }

    test "tokens" {
        try expectTags("speed: f64 = 1,", &.{ .identifier, .colon, .identifier, .equal, .number, .comma, .eof });
        try expectTags("[Offset(0FFh, Kai..: 0x10)]", &.{ .l_bracket, .identifier, .l_paren, .number, .comma, .identifier, .dot_dot, .colon, .number, .r_paren, .r_bracket, .eof });
        try expectTags("fn f(a: [*]const u8, ...) i32;", &.{ .identifier, .identifier, .l_paren, .identifier, .colon, .l_bracket, .star, .r_bracket, .identifier, .identifier, .comma, .ellipsis, .r_paren, .identifier, .semicolon, .eof });
        try expectTags("// plain\n/// doc\n//// plain\nx", &.{ .doc, .identifier, .eof });
        try expectTags("\"a\\\"b\" 1.5 \"open", &.{ .string, .number, .invalid });
    }
};

test {
    _ = tests;
}
