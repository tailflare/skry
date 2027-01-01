//! Parses `.skry` text into an `Ast`. Keywords only count at the start of a declaration, so fields can use them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Ast = @import("Ast.zig");
const lex = @import("lex.zig");
const Token = lex.Token;
const Tag = lex.Tag;

pub const Error = error{ OutOfMemory, ParseFailed };

pub const Diagnostic = struct {
    at: u32 = 0,
    message: []const u8 = "",
};

/// The result's in `arena`, or points into `source`.
pub fn parse(arena: Allocator, source: []const u8, diagnostic: ?*Diagnostic) Error!Ast {
    var p: Parser = .{ .arena = arena, .source = source, .tok = lex.next(source, 0), .diagnostic = diagnostic };
    return .{ .items = try p.items(.eof) };
}

/// An `async` function's result: `Skry.Done` for `void`, else `Skry.Promise<T>`.
pub fn promiseOf(a: std.mem.Allocator, ret: *Ast.Type) error{OutOfMemory}!*Ast.Type {
    const t = try a.create(Ast.Type);
    t.* = .{ .at = ret.at, .end = ret.end, .kind = .{ .name = .{ .path = &.{ "Skry", "Done" } } } };
    if (ret.kind == .name and ret.kind.name.args.len == 0 and ret.kind.name.path.len == 1 and std.mem.eql(u8, ret.kind.name.path[0], "void")) return t;
    const args = try a.alloc(Ast.TypeArg, 1);
    args[0] = .{ .type = ret };
    t.kind = .{ .name = .{ .path = &.{ "Skry", "Promise" }, .args = args } };
    return t;
}

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    tok: Token,
    diagnostic: ?*Diagnostic,

    /// Where the last token ended.
    taken: u32 = 0,

    fn advance(p: *Parser) void {
        p.taken = p.tok.end;
        p.tok = lex.next(p.source, p.tok.end);
    }

    fn peek(p: *Parser) Token {
        return lex.next(p.source, p.tok.end);
    }

    fn text(p: *Parser) []const u8 {
        return p.tok.text(p.source);
    }

    fn isWord(p: *Parser, word: []const u8) bool {
        return p.tok.tag == .identifier and std.mem.eql(u8, p.text(), word);
    }

    fn eat(p: *Parser, tag: Tag) bool {
        if (p.tok.tag != tag) return false;
        p.advance();
        return true;
    }

    fn eatWord(p: *Parser, word: []const u8) bool {
        if (!p.isWord(word)) return false;
        p.advance();
        return true;
    }

    fn expect(p: *Parser, tag: Tag, what: []const u8) Error!Token {
        const t = p.tok;
        if (t.tag != tag) return p.fail(t.start, "expected {s}, found {s}", .{ what, p.describe() });
        p.advance();
        return t;
    }

    fn fail(p: *Parser, at: u32, comptime fmt: []const u8, args: anytype) Error {
        if (p.diagnostic) |d| d.* = .{ .at = at, .message = try std.fmt.allocPrint(p.arena, fmt, args) };
        return error.ParseFailed;
    }

    fn describe(p: *Parser) []const u8 {
        return switch (p.tok.tag) {
            .eof => "the end of the file",
            .doc => "a doc comment",
            .invalid => if (p.text()[0] == '"') "an unclosed string" else "a stray character",
            else => std.fmt.allocPrint(p.arena, "'{s}'", .{p.text()}) catch "a token",
        };
    }

    fn name(p: *Parser) Error![]const u8 {
        return (try p.expect(.identifier, "a name")).text(p.source);
    }

    fn path(p: *Parser) Error!Ast.Path {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(p.arena, try p.name());
        while (p.tok.tag == .dot and p.peek().tag == .identifier) {
            p.advance();
            try parts.append(p.arena, try p.name());
        }
        return parts.toOwnedSlice(p.arena);
    }

    fn string(p: *Parser) Error![]const u8 {
        const t = try p.expect(.string, "a quoted name");
        return p.source[t.start + 1 .. t.end - 1];
    }

    fn new(p: *Parser, value: anytype) Error!*@TypeOf(value) {
        const ptr = try p.arena.create(@TypeOf(value));
        ptr.* = value;
        return ptr;
    }

    // Docs and attributes

    const Head = struct {
        at: u32,
        doc: ?[]const u8,
        attributes: []Ast.Attribute,

        fn empty(h: Head) bool {
            return h.doc == null and h.attributes.len == 0;
        }
    };

    /// The docs and attributes before something, in any order.
    fn head(p: *Parser) Error!Head {
        var doc_at: u32 = 0;
        const before = try p.docs(&doc_at);
        // Starts at its doc, or after docs that aren't its
        const at = if (before != null) doc_at else p.tok.start;
        const attributes = try p.attributeList();
        const after = try p.docs(&doc_at);
        const doc = if (before != null and after != null)
            try std.fmt.allocPrint(p.arena, "{s}\n{s}", .{ before.?, after.? })
        else
            before orelse after;
        return .{ .at = at, .doc = doc, .attributes = attributes };
    }

    /// The `///` lines right before something. A blank line or comment in between means they aren't its docs.
    fn docs(p: *Parser, start: *u32) Error!?[]const u8 {
        if (p.tok.tag != .doc) return null;
        var out: std.ArrayList(u8) = .empty;
        var last_end: u32 = p.tok.start;
        var started = false;
        while (p.tok.tag == .doc) : (p.advance()) {
            if (!started or !touching(p.source[last_end..p.tok.start])) {
                out.clearRetainingCapacity();
                start.* = p.tok.start;
                started = true;
            } else try out.append(p.arena, '\n');
            var line = p.text()[3..];
            if (line.len > 0 and line[0] == ' ') line = line[1..];
            try out.appendSlice(p.arena, std.mem.trimEnd(u8, line, " \t\r"));
            last_end = p.tok.end;
        }
        if (!touching(p.source[last_end..p.tok.start])) return null;
        return try out.toOwnedSlice(p.arena);
    }

    /// Whether there's only space and at most one line break.
    fn touching(between: []const u8) bool {
        var breaks: u32 = 0;
        for (between) |ch| switch (ch) {
            '\n' => breaks += 1,
            ' ', '\t', '\r' => {},
            else => return false,
        };
        return breaks <= 1;
    }

    fn attributeList(p: *Parser) Error![]Ast.Attribute {
        var list: std.ArrayList(Ast.Attribute) = .empty;
        while (p.eat(.l_bracket)) {
            while (true) {
                const at = p.tok.start;
                const attr_name = try p.path();
                const args = if (p.eat(.l_paren)) try p.argList(.r_paren) else null;
                try list.append(p.arena, .{ .at = at, .end = p.taken, .name = attr_name, .args = args });
                if (!p.eat(.comma)) break;
            }
            _ = try p.expect(.r_bracket, "',' or ']'");
        }
        return list.toOwnedSlice(p.arena);
    }

    // Declarations

    /// Items up to and including `end`.
    fn items(p: *Parser, end: Tag) Error![]Ast.Item {
        var list: std.ArrayList(Ast.Item) = .empty;
        while (true) {
            const h = try p.head();
            if (p.tok.tag == end) {
                if (!h.empty()) return p.fail(p.tok.start, "expected a declaration after its doc or attributes", .{});
                p.advance();
                break;
            }
            const word = p.tok.start;
            const visibility: ?Ast.Visibility = if (p.eatWord("public")) .public else if (p.eatWord("internal")) .internal else if (p.eatWord("private")) .private else null;
            const kind = try p.item();
            if (kind == .container and kind.container.extends) {
                if (visibility != null) return p.fail(word, "an extend is seen by what sees its struct, so it can't be public, internal or private", .{});
                if (h.doc != null) return p.fail(h.at, "a struct's doc goes where it's declared, not on an extend", .{});
            }
            if (visibility != null) switch (kind) {
                .use, .define, .targets, .code => return p.fail(word, "public, internal and private can only go on a declaration or a namespace", .{}),
                else => {},
            };
            try list.append(p.arena, .{ .at = h.at, .end = p.taken, .doc = h.doc, .attributes = h.attributes, .visibility = visibility, .kind = kind });
        }
        return list.toOwnedSlice(p.arena);
    }

    fn item(p: *Parser) Error!Ast.Kind {
        const at = p.tok.start;
        if (p.tok.tag != .identifier) return p.fail(at, "expected a declaration, found {s}", .{p.describe()});
        const word = p.text();
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;

        if (is(word, "fn") or is(word, "static") or is(word, "async")) {
            var kind = try p.functionOrStatic();
            if (kind == .function and p.tok.tag == .identifier and p.peek().tag == .l_brace) {
                kind.function.code = try p.code();
                return kind;
            }
            _ = try p.expect(.semicolon, "';'");
            return kind;
        }
        if (is(word, "struct")) return p.container(.struct_);
        if (is(word, "bitfield")) return p.container(.bitfield);
        if (is(word, "union")) return p.container(.union_);
        if (is(word, "trait")) return p.interface();

        p.advance();
        if (is(word, "namespace")) {
            const ns = try p.path();
            if (p.eat(.semicolon)) return .{ .namespace = .{ .name = ns, .items = null } };
            _ = try p.expect(.l_brace, "';' or '{'");
            return .{ .namespace = .{ .name = ns, .items = try p.items(.r_brace) } };
        }
        if (is(word, "code")) return .{ .code = try p.code() };
        if (is(word, "use")) {
            const used = try p.path();
            _ = try p.expect(.semicolon, "';'");
            return .{ .use = used };
        }
        if (is(word, "targets")) return p.targets();
        if (is(word, "extern")) return p.external();
        if (is(word, "extend")) return p.extension();
        if (is(word, "define")) {
            const n = try p.name();
            _ = try p.expect(.semicolon, "';'");
            return .{ .define = n };
        }
        if (is(word, "enum")) return p.enumeration(.enum_);
        if (is(word, "error")) return p.enumeration(.error_);
        if (is(word, "type")) {
            const n = try p.path();
            if (p.eat(.equal)) {
                const aliased = try p.typeExpr();
                _ = try p.expect(.semicolon, "';'");
                return .{ .alias = .{ .name = n, .type = aliased } };
            }
            _ = try p.expect(.colon, "':' and the type it's laid out as, like 'type Handle: usize;', or '=' and the type it names");
            const backing = try p.typeExpr();
            _ = try p.expect(.semicolon, "';'");
            return .{ .thin = .{ .name = n, .backing = backing } };
        }
        if (is(word, "const")) {
            const c = try p.constant();
            _ = try p.expect(.semicolon, "';'");
            return c;
        }
        if (is(word, "opaque")) {
            const n = try p.path();
            const base = if (p.eat(.colon)) try p.typeExpr() else null;
            if (base == null and p.eat(.semicolon)) return .{ .opaque_ = .{ .name = n } };
            return .{ .opaque_ = .{ .name = n, .base = base, .members = try p.members() } };
        }
        if (is(word, "attribute")) {
            const n = try p.name();
            return .{ .attribute = .{ .name = n, .members = try p.members() } };
        }
        return p.fail(at, "expected a declaration, found '{s}'", .{word});
    }

    /// A language's name and its code in braces.
    fn code(p: *Parser) Error!Ast.Code {
        const language = try p.name();
        const open = p.tok;
        if (open.tag != .l_brace) return p.fail(open.start, "expected '{{' and {s} code, found {s}", .{ language, p.describe() });
        const s = p.source;
        const line_end = std.mem.findScalarPos(u8, s, open.end, '\n') orelse s.len;
        const rest = std.mem.trimEnd(u8, s[open.end..line_end], " \t\r");
        var end: usize = open.end + rest.len -| 1;
        if (rest.len == 0) {
            const line = if (std.mem.findScalarLast(u8, s[0..open.start], '\n')) |n| n + 1 else 0;
            const indent = margin(s[line..open.start]);
            end = line_end;
            while (true) {
                if (end >= s.len) return p.fail(open.start, "there's no '}}' indented like the line this starts on", .{});
                const at = end + 1;
                const in = margin(s[at..]);
                end = at + in.len;
                if (end < s.len and s[end] == '}') {
                    if (std.mem.eql(u8, in, indent)) break;
                    if (in.len < indent.len) return p.fail(@intCast(end), "the {s} code's '}}' needs the same indent as the line it starts on", .{language});
                }
                end = std.mem.findScalarPos(u8, s, end, '\n') orelse s.len;
            }
        } else if (rest[rest.len - 1] != '}') return p.fail(open.start, "{s} code has to start on the next line, or end on this one", .{language});
        const text_ = s[open.end..end];
        p.taken = @intCast(end + 1);
        p.tok = lex.next(s, p.taken);
        return .{ .language = language, .text = text_, .at = open.end };
    }

    fn margin(line: []const u8) []const u8 {
        return line[0 .. std.mem.findNone(u8, line, " \t") orelse line.len];
    }

    fn container(p: *Parser, keyword: Ast.Container.Keyword) Error!Ast.Kind {
        p.advance();
        const n = try p.path();
        const generics = try p.genericParams();
        const base = if (p.eat(.colon)) try p.typeExpr() else null;
        // `struct X;` is `struct X {}`
        if (keyword == .struct_ and p.eat(.semicolon)) return .{ .container = .{ .keyword = keyword, .name = n, .generics = generics, .base = base, .members = &.{} } };
        return .{ .container = .{ .keyword = keyword, .name = n, .generics = generics, .base = base, .members = try p.members() } };
    }

    fn interface(p: *Parser) Error!Ast.Kind {
        p.advance();
        const n = try p.path();
        const generics = try p.genericParams();
        var bases: std.ArrayList(*Ast.Type) = .empty;
        if (p.eat(.colon)) {
            try bases.append(p.arena, try p.typeExpr());
            while (p.eat(.comma)) try bases.append(p.arena, try p.typeExpr());
        }
        return .{ .interface = .{ .name = n, .generics = generics, .bases = try bases.toOwnedSlice(p.arena), .members = try p.members() } };
    }

    /// Fields, constants and functions, from `{` to `}`.
    fn members(p: *Parser) Error![]Ast.Item {
        _ = try p.expect(.l_brace, "'{'");
        var list: std.ArrayList(Ast.Item) = .empty;
        while (true) {
            const h = try p.head();
            if (p.tok.tag == .r_brace) {
                if (!h.empty()) return p.fail(p.tok.start, "expected a member after its doc or attributes", .{});
                p.advance();
                break;
            }
            const following = p.peek().tag;
            var listed = true;
            const kind: Ast.Kind = if (p.tok.tag == .identifier and following == .colon)
                .{ .field = try p.field() }
            else if (p.tok.tag == .identifier and (following == .comma or following == .r_brace)) blk: {
                const n = try p.name();
                break :blk .{ .field = .{ .name = n, .type = null } };
            } else if (p.isWord("const")) blk: {
                p.advance();
                break :blk try p.constant();
            } else if (p.isWord("fn") or p.isWord("static") or p.isWord("async")) blk: {
                listed = false;
                var kind = try p.functionOrStatic();
                if (kind == .function and p.eat(.equal)) kind.function.default = try p.expr();
                _ = try p.expect(.semicolon, "';'");
                break :blk kind;
            } else return p.fail(p.tok.start, "expected a field, constant or function, found {s}", .{p.describe()});
            try list.append(p.arena, .{ .at = h.at, .end = p.taken, .doc = h.doc, .attributes = h.attributes, .kind = kind });
            if (listed and p.tok.tag != .r_brace) _ = try p.expect(.comma, "',' or '}'");
        }
        return list.toOwnedSlice(p.arena);
    }

    fn field(p: *Parser) Error!Ast.Field {
        const n = try p.name();
        _ = try p.expect(.colon, "':'");
        var f: Ast.Field = .{ .name = n, .type = try p.typeExpr() };
        if (p.eat(.colon)) f.width = try p.expr();
        if (p.tok.tag == .l_brace) f.bits = try p.members();
        if (p.eat(.equal)) f.default = try p.expr();
        return f;
    }

    /// What's after `const`.
    fn constant(p: *Parser) Error!Ast.Kind {
        const n = try p.name();
        _ = try p.expect(.colon, "':' and a type");
        const t = try p.typeExpr();
        _ = try p.expect(.equal, "'='");
        return .{ .constant = .{ .name = n, .type = t, .value = try p.expr() } };
    }

    /// `[static] [async] fn ...` or `static name: T`, up to the `;`.
    fn functionOrStatic(p: *Parser) Error!Ast.Kind {
        const is_static = p.eatWord("static");
        const is_async = p.eatWord("async");
        if (!p.eatWord("fn")) {
            if (!is_static or is_async) return p.fail(p.tok.start, "expected 'fn', found {s}", .{p.describe()});
            const n = try p.name();
            if (p.tok.tag == .semicolon) return .{ .static = .{ .name = n, .type = null } };
            _ = try p.expect(.colon, "':' and a type");
            const t = try p.typeExpr();
            return .{ .static = .{ .name = n, .type = t, .default = if (p.eat(.equal)) try p.expr() else null } };
        }
        const n = try p.path();
        var generics: std.ArrayList(Ast.Generic) = .empty;
        if (p.eat(.l_angle)) while (true) {
            const at = p.tok.start;
            const t = try p.name();
            const can_be: Ast.Generic.CanBe = if (!p.eat(.colon)) .any else if (p.eatWord("trait")) .trait else if (p.eatWord("struct")) .@"struct" else if (p.eatWord("fn")) .@"fn" else return p.fail(p.tok.start, "expected trait, struct or fn, like `{s}: trait`", .{t});
            try generics.append(p.arena, .{ .at = at, .name = t, .can_be = can_be });
            if (p.eat(.r_angle)) break;
            _ = try p.expect(.comma, "',' or '>'");
        }
        _ = try p.expect(.l_paren, "'('");
        const params = try p.paramList();
        const ret = try p.typeExpr();
        return .{ .function = .{ .name = n, .generics = generics.items, .params = params.list, .variadic = params.variadic, .ret = if (is_async) try promiseOf(p.arena, ret) else ret, .is_static = is_static } };
    }

    const Params = struct { list: []Ast.Param, variadic: bool };

    /// Parameters from after `(` to `)`.
    fn paramList(p: *Parser) Error!Params {
        var list: std.ArrayList(Ast.Param) = .empty;
        while (!p.eat(.r_paren)) {
            if (p.eat(.ellipsis)) {
                _ = try p.expect(.r_paren, "')' after '...', as it has to be last");
                return .{ .list = try list.toOwnedSlice(p.arena), .variadic = true };
            }
            const attributes = try p.attributeList();
            const at = p.tok.start;
            const n = try p.name();
            _ = try p.expect(.colon, "':' and a type");
            const t = try p.typeExpr();
            try list.append(p.arena, .{ .at = at, .name = n, .type = t, .attributes = attributes, .default = if (p.eat(.equal)) try p.expr() else null });
            if (p.tok.tag != .r_paren) _ = try p.expect(.comma, "',' or ')'");
        }
        return .{ .list = try list.toOwnedSlice(p.arena), .variadic = false };
    }

    fn genericParams(p: *Parser) Error![]Ast.Generic {
        if (!p.eat(.l_angle)) return &.{};
        var list: std.ArrayList(Ast.Generic) = .empty;
        while (!p.eat(.r_angle)) {
            const at = p.tok.start;
            var g: Ast.Generic = .{ .at = at, .name = try p.name() };
            // `F: fn` is any function type, and `N: fn(...)` would be a number of one
            if (p.eat(.colon)) {
                if (p.isWord("fn") and p.peek().tag != .l_paren) {
                    p.advance();
                    g.can_be = .@"fn";
                } else g.type = try p.typeExpr();
            }
            try list.append(p.arena, g);
            if (p.tok.tag != .r_angle) _ = try p.expect(.comma, "',' or '>'");
        }
        if (list.items.len == 0) return p.fail(p.tok.start, "expected a parameter between '<' and '>'", .{});
        return list.toOwnedSlice(p.arena);
    }

    fn targets(p: *Parser) Error!Ast.Kind {
        const n = try p.name();
        _ = try p.expect(.l_brace, "'{'");
        var tags: std.ArrayList(Ast.Targets.Tag) = .empty;
        while (true) {
            const h = try p.head();
            if (p.eat(.r_brace)) {
                if (!h.empty()) return p.fail(h.at, "expected a tag after its doc or attributes", .{});
                break;
            }
            const at = p.tok.start;
            const tag = try p.name();
            var platforms: std.ArrayList(Ast.Targets.Platform) = .empty;
            const base: ?u32 = base: {
                if (p.tok.tag != .colon) break :base null;
                const named = p.peek();
                for (tags.items, 0..) |t, i| if (std.mem.eql(u8, t.name, p.source[named.start..named.end])) {
                    p.advance();
                    p.advance();
                    break :base @intCast(i);
                }
                break :base null;
            };
            if (base) |i| {
                try platforms.appendSlice(p.arena, tags.items[i].platforms);
            } else if (p.eat(.colon)) {
                if (p.eat(.l_brace)) {
                    while (true) {
                        try platforms.append(p.arena, try p.platform());
                        if (p.eat(.r_brace)) break;
                        _ = try p.expect(.comma, "',' or '}'");
                        if (p.eat(.r_brace)) break;
                    }
                } else try platforms.append(p.arena, try p.platform());
            }
            try tags.append(p.arena, .{ .at = at, .end = p.taken, .doc = h.doc, .attributes = h.attributes, .name = tag, .platforms = try platforms.toOwnedSlice(p.arena), .base = base, .inherited = if (base) |i| try p.inherited(h.attributes, tags.items[i]) else &.{} });
            if (p.tok.tag != .r_brace) _ = try p.expect(.comma, "',' or '}'");
        }
        if (tags.items.len == 0) return p.fail(p.tok.start, "expected tags, like targets Game {{ V1, V2 }}", .{});
        return .{ .targets = .{ .name = n, .tags = try tags.toOwnedSlice(p.arena) } };
    }

    /// What `from` has that isn't in `own`, by the last part of its name.
    fn inherited(p: *Parser, own: []const Ast.Attribute, from: Ast.Targets.Tag) Error![]const Ast.Attribute {
        var list: std.ArrayList(Ast.Attribute) = .empty;
        for ([_][]const Ast.Attribute{ from.attributes, from.inherited }) |all| for (all) |x| {
            for (own) |o| {
                if (std.mem.eql(u8, o.name[o.name.len - 1], x.name[x.name.len - 1])) break;
            } else try list.append(p.arena, x);
        }
        return list.toOwnedSlice(p.arena);
    }

    fn isOs(n: []const u8) bool {
        return std.mem.eql(u8, n, "windows") or std.mem.eql(u8, n, "linux") or std.mem.eql(u8, n, "macos");
    }

    /// `x64`, `windows` or `windows-x64`.
    fn platform(p: *Parser) Error!Ast.Targets.Platform {
        const at = p.tok.start;
        var n = try p.name();
        if (isOs(n) and p.eat(.minus)) n = try std.fmt.allocPrint(p.arena, "{s}-{s}", .{ n, try p.name() });
        return .{ .at = at, .name = n };
    }

    /// `extern struct X;`, `extern union X;` or `extern enum X;`.
    fn external(p: *Parser) Error!Ast.Kind {
        const at = p.tok.start;
        const word = try p.name();
        const kind: enum { struct_, union_, enum_ } = if (std.mem.eql(u8, word, "struct")) .struct_ else if (std.mem.eql(u8, word, "union")) .union_ else if (std.mem.eql(u8, word, "enum")) .enum_ else return p.fail(at, "extern goes before struct, union or enum, not '{s}'", .{word});
        const n = try p.path();
        _ = try p.expect(.semicolon, "';', as an extern declaration has no body");
        return switch (kind) {
            .struct_ => .{ .container = .{ .keyword = .struct_, .name = n, .members = &.{}, .external = true } },
            .union_ => .{ .container = .{ .keyword = .union_, .name = n, .members = &.{}, .external = true } },
            .enum_ => .{ .enumeration = .{ .keyword = .enum_, .name = n, .members = &.{}, .external = true } },
        };
    }

    /// `extend struct X { ... }`.
    fn extension(p: *Parser) Error!Ast.Kind {
        if (!p.eatWord("struct")) return p.fail(p.tok.start, "only a struct can be extended, like `extend struct X {{ ... }}`", .{});
        return .{ .container = .{ .keyword = .struct_, .name = try p.path(), .members = try p.members(), .extends = true } };
    }

    fn enumeration(p: *Parser, keyword: @FieldType(Ast.Enumeration, "keyword")) Error!Ast.Kind {
        return .{ .enumeration = try p.enumerationNamed(keyword, try p.path()) };
    }

    fn enumerationNamed(p: *Parser, keyword: @FieldType(Ast.Enumeration, "keyword"), n: Ast.Path) Error!Ast.Enumeration {
        const backing = if (p.eat(.colon)) try p.typeExpr() else null;
        _ = try p.expect(.l_brace, "'{'");
        var list: std.ArrayList(Ast.Enumeration.Member) = .empty;
        while (true) {
            const h = try p.head();
            if (p.eat(.r_brace)) {
                if (!h.empty()) return p.fail(h.at, "expected a member after its doc or attributes", .{});
                break;
            }
            var m: Ast.Enumeration.Member = .{ .at = p.tok.start, .doc = h.doc, .attributes = h.attributes, .name = try p.name() };
            if (p.eat(.equal)) m.value = try p.expr();
            m.end = p.taken;
            try list.append(p.arena, m);
            if (p.tok.tag != .r_brace) _ = try p.expect(.comma, "',' or '}'");
        }
        return .{ .keyword = keyword, .name = n, .backing = backing, .members = try list.toOwnedSlice(p.arena) };
    }

    // Types

    fn typeExpr(p: *Parser) Error!*Ast.Type {
        const t = try p.typeExprOpen();
        t.end = p.taken;
        return t;
    }

    fn typeExprOpen(p: *Parser) Error!*Ast.Type {
        const t = try p.typePrefix();
        if (p.tok.tag != .bang) return t;
        p.advance();
        return p.new(Ast.Type{ .at = t.at, .kind = .{ .error_union = .{ .set = t, .payload = try p.typeExpr() } } });
    }

    fn typePrefix(p: *Parser) Error!*Ast.Type {
        const at = p.tok.start;
        switch (p.tok.tag) {
            .star => {
                p.advance();
                return p.pointer(at, false);
            },
            .question => {
                p.advance();
                return p.new(Ast.Type{ .at = at, .kind = .{ .optional = try p.typeExpr() } });
            },
            .l_bracket => {
                p.advance();
                if (p.eat(.star)) {
                    _ = try p.expect(.r_bracket, "']' after '[*'");
                    return p.pointer(at, true);
                }
                if (p.eat(.r_bracket)) {
                    const is_const = p.eatWord("const");
                    return p.new(Ast.Type{ .at = at, .kind = .{ .slice = .{ .child = try p.typeExpr(), .constant = is_const } } });
                }
                const len = try p.expr();
                _ = try p.expect(.r_bracket, "']'");
                return p.new(Ast.Type{ .at = at, .kind = .{ .array = .{ .len = len, .child = try p.typeExpr() } } });
            },
            .identifier => {
                if (p.isWord("fn")) {
                    p.advance();
                    _ = try p.expect(.l_paren, "'('");
                    const ps = try p.paramList();
                    return p.new(Ast.Type{ .at = at, .kind = .{ .function = .{ .params = ps.list, .variadic = ps.variadic, .ret = try p.typeExpr() } } });
                }
                if (p.startsInline("enum")) {
                    p.advance();
                    const e = try p.new(try p.enumerationNamed(.enum_, &.{}));
                    return p.new(Ast.Type{ .at = at, .kind = .{ .enumeration = e } });
                }
                if (p.inlineKeyword()) |keyword| {
                    p.advance();
                    const base = if (p.eat(.colon)) try p.typeExpr() else null;
                    const c = try p.new(Ast.Container{ .keyword = keyword, .name = &.{}, .base = base, .members = try p.members() });
                    return p.new(Ast.Type{ .at = at, .kind = .{ .container = c } });
                }
                if (p.isWord("any") and p.peek().tag == .identifier) {
                    p.advance();
                    return p.new(Ast.Type{ .at = at, .kind = .{ .any = try p.path() } });
                }
                const n = try p.path();
                var args: std.ArrayList(Ast.TypeArg) = .empty;
                if (p.eat(.l_angle)) {
                    while (!p.eat(.r_angle)) {
                        try args.append(p.arena, if (p.tok.tag == .number) .{ .number = try p.expr() } else .{ .type = try p.typeExpr() });
                        if (p.tok.tag != .r_angle) _ = try p.expect(.comma, "',' or '>'");
                    }
                    if (args.items.len == 0) return p.fail(p.tok.start, "expected a type between '<' and '>'", .{});
                }
                return p.new(Ast.Type{ .at = at, .kind = .{ .name = .{ .path = n, .args = try args.toOwnedSlice(p.arena) } } });
            },
            else => return p.fail(at, "expected a type, found {s}", .{p.describe()}),
        }
    }

    /// What's after `*` or `[*]`: `const`, `volatile` and the type.
    fn pointer(p: *Parser, at: u32, many: bool) Error!*Ast.Type {
        var ptr: Ast.Pointer = .{ .child = undefined, .many = many };
        while (true) {
            if (p.eatWord("const")) {
                ptr.constant = true;
            } else if (p.eatWord("volatile")) {
                ptr.@"volatile" = true;
            } else break;
        }
        ptr.child = try p.typeExpr();
        return p.new(Ast.Type{ .at = at, .kind = .{ .pointer = ptr } });
    }

    /// Whether an inline `struct`, `union` or `bitfield` starts here.
    fn inlineKeyword(p: *Parser) ?Ast.Container.Keyword {
        if (p.startsInline("struct")) return .struct_;
        if (p.startsInline("union")) return .union_;
        if (p.startsInline("bitfield")) return .bitfield;
        return null;
    }

    fn startsInline(p: *Parser, keyword: []const u8) bool {
        if (!p.isWord(keyword)) return false;
        const following = p.peek().tag;
        return following == .l_brace or following == .colon;
    }

    // Expressions

    fn expr(p: *Parser) Error!*Ast.Expr {
        var lhs = try p.term();
        while (true) {
            const op: Ast.Expr.Op = switch (p.tok.tag) {
                .plus => .add,
                .minus => .sub,
                else => return lhs,
            };
            p.advance();
            lhs = try p.binary(op, lhs, try p.term());
        }
    }

    fn term(p: *Parser) Error!*Ast.Expr {
        var lhs = try p.unary();
        while (true) {
            const op: Ast.Expr.Op = switch (p.tok.tag) {
                .star => .mul,
                .slash => .div,
                .percent => .mod,
                else => return lhs,
            };
            p.advance();
            lhs = try p.binary(op, lhs, try p.unary());
        }
    }

    fn unary(p: *Parser) Error!*Ast.Expr {
        const at = p.tok.start;
        if (p.eat(.minus)) return p.new(Ast.Expr{ .at = at, .kind = .{ .negate = try p.unary() } });
        return p.primary();
    }

    fn binary(p: *Parser, op: Ast.Expr.Op, lhs: *Ast.Expr, rhs: *Ast.Expr) Error!*Ast.Expr {
        return p.new(Ast.Expr{ .at = lhs.at, .kind = .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } } });
    }

    fn primary(p: *Parser) Error!*Ast.Expr {
        const at = p.tok.start;
        switch (p.tok.tag) {
            .number => {
                const t = p.text();
                p.advance();
                return p.new(Ast.Expr{ .at = at, .kind = .{ .number = t } });
            },
            .string => return p.new(Ast.Expr{ .at = at, .kind = .{ .string = try p.string() } }),
            .identifier => {
                const n = try p.path();
                if (p.eat(.l_paren)) return p.new(Ast.Expr{ .at = at, .kind = .{ .call = .{ .callee = n, .args = try p.argList(.r_paren) } } });
                return p.new(Ast.Expr{ .at = at, .kind = .{ .path = n } });
            },
            .l_brace => {
                p.advance();
                return p.new(Ast.Expr{ .at = at, .kind = .{ .literal = try p.argList(.r_brace) } });
            },
            .l_paren => {
                p.advance();
                const inner = try p.expr();
                _ = try p.expect(.r_paren, "')'");
                return inner;
            },
            .l_bracket => {
                p.advance();
                const inner = try p.expr();
                _ = try p.expect(.r_bracket, "']'");
                return p.new(Ast.Expr{ .at = at, .kind = .{ .bracket = inner } });
            },
            else => return p.fail(at, "expected a value, found {s}", .{p.describe()}),
        }
    }

    /// Arguments or entries, from after the bracket to `close`.
    fn argList(p: *Parser, close: Tag) Error![]Ast.Arg {
        var list: std.ArrayList(Ast.Arg) = .empty;
        const closer = if (close == .r_paren) "',' or ')'" else "',' or '}'";
        while (!p.eat(close)) {
            try list.append(p.arena, try p.arg(close));
            if (p.tok.tag != close) _ = try p.expect(.comma, closer);
        }
        return list.toOwnedSlice(p.arena);
    }

    /// `value`, `V2..: value`, `"key": value`, or only tags like `Only(..V2)`.
    fn arg(p: *Parser, close: Tag) Error!Ast.Arg {
        const at = p.tok.start;
        const saved = p.tok;
        const saved_taken = p.taken;
        if (p.tok.tag == .string or p.tok.tag == .number or p.tok.tag == .minus) {
            const key = try p.expr();
            if (p.eat(.colon)) return .{ .at = at, .key_value = key, .value = try p.expr() };
            return .{ .at = at, .value = key };
        }
        if (try p.picks()) |ps| {
            if (p.eat(.colon)) return .{ .at = at, .key = ps, .value = try p.expr() };
            // A platform like `linux-x64` is never an expression
            const plain = ps.len == 1 and ps[0].range == .one and !ps[0].negated and std.mem.indexOfScalar(u8, ps[0].name, '-') == null;
            if (!plain and (p.tok.tag == .comma or p.tok.tag == close))
                return .{ .at = at, .value = try p.new(Ast.Expr{ .at = at, .kind = .{ .picks = ps } }) };
        }
        p.tok = saved;
        p.taken = saved_taken;
        return .{ .at = at, .value = try p.expr() };
    }

    /// `V3`, `V2..`, `..V2`, `V1 | V2`, `linux` or `linux-x64`. Null if it's none of those, and the caller goes back.
    fn picks(p: *Parser) Error!?[]Ast.Pick {
        var list: std.ArrayList(Ast.Pick) = .empty;
        while (true) {
            var pick: Ast.Pick = .{ .name = "" };
            if (p.eat(.bang)) pick.negated = true;
            if (p.eat(.dot_dot)) pick.range = .through;
            if (p.tok.tag != .identifier) return null;
            pick.name = p.text();
            p.advance();
            if (pick.range == .one and isOs(pick.name) and p.eat(.minus)) {
                if (p.tok.tag != .identifier) return null;
                pick.name = try std.fmt.allocPrint(p.arena, "{s}-{s}", .{ pick.name, p.text() });
                p.advance();
            }
            if (pick.range == .one and p.eat(.dot_dot)) pick.range = .onward;
            try list.append(p.arena, pick);
            if (!p.eat(.pipe)) return try list.toOwnedSlice(p.arena);
        }
    }
};

const tests = struct {
    const testing = std.testing;

    fn parseText(arena: *std.heap.ArenaAllocator, source: []const u8) !Ast {
        var d: Diagnostic = .{};
        return parse(arena.allocator(), source, &d) catch |err| {
            std.debug.print("{s} at {d}\n", .{ d.message, d.at });
            return err;
        };
    }

    fn fieldType(ast: Ast, member: usize) *Ast.Type {
        return ast.items[0].kind.container.members[member].kind.field.type.?;
    }

    test "items end just past their last token, so their text can be replaced" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const source = "/// Where\n[Size(8)] struct Pos { x: f32, [Hex] y: u32 }\nfn f() void;\nnamespace T { static n: u32 = 1; }";
        const ast = try parseText(&arena, source);
        try testing.expectEqualStrings("/// Where\n[Size(8)] struct Pos { x: f32, [Hex] y: u32 }", source[ast.items[0].at..ast.items[0].end]);
        const members = ast.items[0].kind.container.members;
        try testing.expectEqualStrings("x: f32", source[members[0].at..members[0].end]);
        try testing.expectEqualStrings("[Hex] y: u32", source[members[1].at..members[1].end]);
        try testing.expectEqualStrings("fn f() void;", source[ast.items[1].at..ast.items[1].end]);
        const n = ast.items[2].kind.namespace.items.?[0];
        try testing.expectEqualStrings("static n: u32 = 1;", source[n.at..n.end]);
    }

    test "a doc is the /// lines right before something, a blank line or comment parting them" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const source =
            \\/// Types for a made-up program.
            \\//// A plain comment, not a doc.
            \\
            \\// ---- Types ----
            \\
            \\/// Where a thing is.
            \\///
            \\/// In world units.
            \\struct Vec3 { x: f32 }
            \\
            \\/// Left alone.
            \\
            \\struct Bare { x: f32 }
        ;
        const ast = try parseText(&arena, source);
        try testing.expectEqualStrings("Where a thing is.\n\nIn world units.", ast.items[0].doc.?);
        try testing.expect(std.mem.startsWith(u8, source[ast.items[0].at..], "/// Where"));
        try testing.expect(ast.items[1].doc == null);
        try testing.expect(std.mem.startsWith(u8, source[ast.items[1].at..], "struct Bare"));
    }

    test "pointers: one or many, const and volatile" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "struct P { a: *u8, b: *const u8, c: [*]const volatile u8, d: ?[*]u16, e: *const *u8, f: []const u8 }");
        const a = fieldType(ast, 0).kind.pointer;
        try testing.expect(!a.many and !a.constant and !a.@"volatile");
        const b = fieldType(ast, 1).kind.pointer;
        try testing.expect(!b.many and b.constant);
        const c = fieldType(ast, 2).kind.pointer;
        try testing.expect(c.many and c.constant and c.@"volatile");
        const d = fieldType(ast, 3).kind.optional.kind.pointer;
        try testing.expect(d.many and !d.constant);
        // Each level on its own, like in C
        const e = fieldType(ast, 4).kind.pointer;
        try testing.expect(e.constant and !e.child.kind.pointer.constant);
        try testing.expect(fieldType(ast, 5).kind.slice.constant);
    }

    test "a variadic function, and a function pointer that is" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "fn printf(format: cstring, ...) i32;\ntype Log = *fn(level: u32, ...) void;\nfn none() void;");
        const f = ast.items[0].kind.function;
        try testing.expect(f.variadic and f.params.len == 1);
        try testing.expect(ast.items[1].kind.alias.type.kind.pointer.child.kind.function.variadic);
        try testing.expect(!ast.items[2].kind.function.variadic);
        try testing.expectError(error.ParseFailed, parse(arena.allocator(), "fn f(..., a: u32) void;", null));
        try testing.expectError(error.ParseFailed, parse(arena.allocator(), "fn f<T: enum>(a: T) void;", null));
    }

    test "inline types in fields" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "struct Event { kind: u32, data: union { key: u32, pos: struct { x: f32, y: f32 } }, flags: bitfield: u32 { on: bool }, items: [0]u32, how: enum: u8 { slow, fast = 4 }, why: enum { none } }");
        const data = fieldType(ast, 1).kind.container;
        try testing.expectEqual(.union_, data.keyword);
        try testing.expectEqual(0, data.name.len);
        try testing.expectEqual(.struct_, data.members[1].kind.field.type.?.kind.container.keyword);
        const flags = fieldType(ast, 2).kind.container;
        try testing.expectEqual(.bitfield, flags.keyword);
        try testing.expect(flags.base != null);
        try testing.expectEqualStrings("0", fieldType(ast, 3).kind.array.len.kind.number);
        const how = fieldType(ast, 4).kind.enumeration;
        try testing.expectEqualStrings("fast", how.members[1].name);
        try testing.expect(how.backing != null);
        try testing.expectEqual(null, fieldType(ast, 5).kind.enumeration.backing);
    }

    test "a thin type over a number or a struct, an alias, and an opaque with a size" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "type Window: isize;\ntype Point: Vec2;\ntype Name = cstring;\n[Size(40), Align(8)] opaque Lock;");
        try testing.expectEqualStrings("isize", ast.items[0].kind.thin.backing.kind.name.path[0]);
        try testing.expectEqualStrings("Vec2", ast.items[1].kind.thin.backing.kind.name.path[0]);
        try testing.expectEqualStrings("cstring", ast.items[2].kind.alias.type.kind.name.path[0]);
        try testing.expectEqualStrings("Lock", ast.items[3].kind.opaque_.name[0]);
        try testing.expectEqual(2, ast.items[3].attributes.len);
    }

    test "a struct without a body is an empty one, and an extern one is filled by another" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "struct Marker;\nextern struct Vec2;\nextern enum Format;");
        try testing.expectEqual(0, ast.items[0].kind.container.members.len);
        try testing.expect(!ast.items[0].kind.container.external);
        try testing.expect(ast.items[1].kind.container.external);
        try testing.expect(ast.items[2].kind.enumeration.external);
    }

    test "an extend has only attributes, a name and members" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const ast = try parseText(&arena, "extend struct A.B { [Offset(8)] x: u32, fn f() void; }\nstruct C { extend: u32 }");
        const x = ast.items[0].kind.container;
        try testing.expect(x.extends);
        try testing.expectEqualStrings("B", x.name[1]);
        try testing.expectEqual(2, x.members.len);
        try testing.expect(!ast.items[1].kind.container.extends);
        for ([_][]const u8{ "extend union A {}", "extend struct A;", "extend struct A: B {}", "public extend struct A {}", "/// Doc.\nextend struct A {}" }) |source|
            try testing.expectError(error.ParseFailed, parse(arena.allocator(), source, null));
    }
};

test {
    _ = tests;
}
