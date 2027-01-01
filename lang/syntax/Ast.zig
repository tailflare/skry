//! What the parser gives. Nothing's checked yet. Positions are byte offsets into the source.

pub const Visibility = @import("../Unit.zig").Visibility;

items: []Item,

pub const Path = []const []const u8;

pub const Item = struct {
    at: u32,

    /// Just after its last token, so its text can be replaced.
    end: u32 = 0,

    /// Its `///` lines without the slashes.
    doc: ?[]const u8 = null,

    attributes: []Attribute = &.{},

    /// Whether it says `public`, `internal` or `private`.
    visibility: ?Visibility = null,

    kind: Kind,
};

pub const Kind = union(enum) {
    namespace: Namespace,
    use: Path,
    targets: Targets,

    /// `define Demo;`, a build option.
    define: []const u8,

    container: Container,
    enumeration: Enumeration,

    /// `type X: T;`, its own type with `T`'s layout.
    thin: Thin,

    /// `type X = T;`, another name for `T`.
    alias: Alias,

    constant: Constant,
    field: Field,

    /// `opaque X;`, or with a base and functions, `opaque X: Base { ... }`. A size would be in its attributes.
    opaque_: Opaque,

    function: Function,
    static: Static,
    interface: Interface,

    /// `code js { ... }`, for a tool to run.
    code: Code,

    /// `attribute Range { min: f64, max: f64 }`.
    attribute: AttributeDecl,
};

/// Code in a tool's language. It ends with its line, or at the first `}` indented like its first line.
pub const Code = struct {
    language: []const u8,

    /// The text between its braces, and where it starts.
    text: []const u8,

    at: u32,
};

pub const Namespace = struct {
    name: Path,

    /// Null for `namespace X;`, which covers the rest of the file.
    items: ?[]Item,
};

/// `targets Game { V1: x86, V2: { x86, x64 }, V3, V3Jp: V3 }`. No platform means all of them.
pub const Targets = struct {
    name: []const u8,
    tags: []Tag,

    pub const Tag = struct {
        at: u32,
        end: u32 = 0,
        doc: ?[]const u8 = null,
        attributes: []Attribute = &.{},
        name: []const u8,

        /// Its base's, if it has one.
        platforms: []const Platform,

        /// The tag before it that it's built on.
        base: ?u32 = null,

        /// Its base's attributes, without those it has its own of.
        inherited: []const Attribute = &.{},
    };

    /// Like `x64`, `windows` or `linux-x64`.
    pub const Platform = struct {
        at: u32,
        name: []const u8,
    };
};

pub const Container = struct {
    keyword: Keyword,

    /// Empty if it's inline, like a field's `union { a: u32, b: f32 }`.
    name: Path,

    generics: []Generic = &.{},

    /// A struct's base, a bitfield's backing type or a union's tag.
    base: ?*Type = null,

    members: []Item,

    /// `extern struct X;`, filled by another declaration of its name, like one a program's types are reflected into.
    external: bool = false,

    /// `extend struct X { ... }`, more of a struct declared elsewhere in its library.
    extends: bool = false,

    pub const Keyword = enum { struct_, bitfield, union_ };
};

pub const Generic = struct {
    at: u32,
    name: []const u8,

    /// Set if it's a number, like `N: usize`.
    type: ?*Type = null,

    /// Which types it takes. A generic type's is `any` or `fn`.
    can_be: CanBe = .any,

    pub const CanBe = enum {
        /// `T`, any named type that isn't a trait.
        any,

        /// `T: struct`.
        @"struct",

        /// `T: trait`.
        trait,

        /// `F: fn`, any function type.
        @"fn",
    };
};

/// An enum or an error set.
pub const Enumeration = struct {
    keyword: enum { enum_, error_ },
    name: Path,
    backing: ?*Type = null,
    members: []Member,

    /// `extern enum X;`, filled by another declaration of its name.
    external: bool = false,

    pub const Member = struct {
        at: u32,
        end: u32 = 0,
        doc: ?[]const u8 = null,
        attributes: []Attribute = &.{},
        name: []const u8,
        value: ?*Expr = null,
    };
};

pub const Thin = struct {
    name: Path,
    backing: *Type,
};

pub const Alias = struct {
    name: Path,
    type: *Type,
};

pub const Constant = struct {
    name: []const u8,
    type: *Type,
    value: *Expr,
};

pub const Field = struct {
    name: []const u8,

    /// Null if a union member holds nothing.
    type: ?*Type,

    /// Bits, like `job: Job: 4`.
    width: ?*Expr = null,

    /// An inline bitfield's members, like `relation: u8 { party: bool }`.
    bits: ?[]Item = null,

    default: ?*Expr = null,
};

pub const Function = struct {
    name: Path,

    /// Like `fn get<T: trait>() ?T`. Only in traits.
    generics: []const Generic = &.{},

    params: []Param,

    /// Ends in `...`, like C's `printf`.
    variadic: bool = false,

    ret: *Type,

    /// Called without an object.
    is_static: bool = false,

    /// Its code, like `fn f() void js { ... }`.
    code: ?Code = null,

    /// What it gives if left out, like `fn stop() void = {}`. Only in traits.
    default: ?*Expr = null,
};

pub const Param = struct {
    at: u32,
    name: []const u8,
    type: *Type,
    attributes: []const Attribute = &.{},
    default: ?*Expr = null,
};

pub const Static = struct {
    name: []const u8,

    /// Null for `static x;`, which is only a place.
    type: ?*Type,

    default: ?*Expr = null,
};

pub const Opaque = struct {
    name: Path,
    base: ?*Type = null,
    members: []Item = &.{},
};

/// A trait.
pub const Interface = struct {
    name: Path,
    generics: []Generic = &.{},
    bases: []*Type = &.{},
    members: []Item,
};

pub const AttributeDecl = struct {
    name: []const u8,
    members: []Item,
};

pub const Attribute = struct {
    at: u32,

    /// Just after its last token.
    end: u32 = 0,

    name: Path,

    /// Null without brackets, like `[Winapi]`.
    args: ?[]Arg,
};

/// An argument or an entry: `value` or `key: value`.
pub const Arg = struct {
    at: u32,
    key: ?[]Pick = null,

    /// A map key that isn't a name, like `"fdk"` or `3`.
    key_value: ?*Expr = null,

    value: *Expr,
};

/// A tag or name in a key or `Only`. Joined with `|`, like `V1 | V2`.
pub const Pick = struct {
    name: []const u8,
    range: enum { one, onward, through } = .one,

    /// `!Demo`, where it isn't.
    negated: bool = false,
};

pub const Expr = struct {
    at: u32,
    kind: union(enum) {
        /// As written, like `0x10`, `0FFh` or `1.5`.
        number: []const u8,

        /// What's between the quotes, with its escapes.
        string: []const u8,

        path: Path,

        /// Only tags, like `..V2` or `V1 | V2`.
        picks: []Pick,

        call: struct { callee: Path, args: []Arg },
        literal: []Arg,
        negate: *Expr,

        /// `[x]`, only in an `expr`.
        bracket: *Expr,

        binary: struct { op: Op, lhs: *Expr, rhs: *Expr },
    },

    pub const Op = enum { add, sub, mul, div, mod };
};

pub const Type = struct {
    at: u32,

    /// Just after its last token, so it can be replaced.
    end: u32 = 0,

    kind: union(enum) {
        name: struct { path: Path, args: []TypeArg = &.{} },
        pointer: Pointer,
        optional: *Type,
        slice: struct { child: *Type, constant: bool = false },
        array: struct { len: *Expr, child: *Type },
        error_union: struct { set: *Type, payload: *Type },
        function: struct { params: []Param, variadic: bool = false, ret: *Type },

        /// `any Solver`, a field's struct with that attribute.
        any: Path,

        /// A field's inline `struct { ... }`, `union { ... }` or `bitfield: u32 { ... }`.
        container: *Container,

        /// A field's inline `enum: u32 { ... }`.
        enumeration: *Enumeration,
    },
};

/// `*T` or `[*]T`, maybe `const` or `volatile`.
pub const Pointer = struct {
    child: *Type,

    /// `[*]T`, for any number of them.
    many: bool = false,

    constant: bool = false,
    @"volatile": bool = false,
};

pub const TypeArg = union(enum) {
    type: *Type,
    number: *Expr,
};
