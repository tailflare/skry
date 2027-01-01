//! A checked unit. Everything the generators need, already worked out.

const std = @import("std");

const Unit = @This();

files: []const File,
decls: []const Decl,

/// Every type used, once each. A `TypeId` is an index into it.
types: []const Type,

/// Target sets, like a game's versions.
targets: []const Targets,

/// Namespaces with attributes or code, and the ones inside them.
namespaces: []const Namespace = &.{},

/// Every mix of platform and target tags.
variants: []const Variant,

/// The `define`s it was checked with.
defined: []const []const u8,

/// The libraries it uses, then Skry's own.
libraries: []const Library,

/// Finds structs in other units, for what's in an `any` field. Set by what loads the unit, and never written.
finder: ?Finder = null,

pub const DeclId = enum(u32) { _ };
pub const TypeId = enum(u32) { _ };

pub const Finder = struct {
    ctx: ?*anyopaque,

    /// The struct named `name`, for `from`'s `variant`. With a `hash`, it has to be the same.
    find: *const fn (ctx: ?*anyopaque, from: *const Unit, variant: usize, name: []const u8, hash: ?u64) ?Struct,
};

/// A struct in some unit.
pub const Struct = struct { unit: *const Unit, variant: usize, type: TypeId };

pub const File = struct {
    path: []const u8,
    source: []const u8,

    /// Its library's index, or null for the unit's own.
    library: ?u32 = null,
};

pub const Library = struct {
    /// Its name in `skry.json`, like `Win32`.
    name: []const u8,
};

/// The library Skry's own declarations are in. Always last.
pub const skry_library = "Skry";

/// Where something's written.
pub const Source = struct {
    file: u32,
    at: u32,
};

pub const Platform = enum(u3) {
    windows_x86,
    windows_x64,
    windows_arm64,
    linux_x86,
    linux_x64,
    linux_arm64,
    macos_x64,
    macos_arm64,

    pub const all = std.enums.values(Platform);

    pub fn pointerSize(p: Platform) u8 {
        return switch (p) {
            .windows_x86, .linux_x86 => 4,
            else => 8,
        };
    }

    pub fn os(p: Platform) Os {
        return switch (p) {
            .windows_x86, .windows_x64, .windows_arm64 => .windows,
            .linux_x86, .linux_x64, .linux_arm64 => .linux,
            .macos_x64, .macos_arm64 => .macos,
        };
    }

    pub fn arch(p: Platform) Arch {
        return switch (p) {
            .windows_x86, .linux_x86 => .x86,
            .windows_x64, .linux_x64, .macos_x64 => .x64,
            .windows_arm64, .linux_arm64, .macos_arm64 => .arm64,
        };
    }

    pub const Os = enum { windows, linux, macos };
    pub const Arch = enum { x86, x64, arm64 };

    pub fn name(p: Platform) []const u8 {
        return switch (p) {
            inline else => |t| comptime blk: {
                var n: [@tagName(t).len]u8 = @tagName(t).*;
                std.mem.replaceScalar(u8, &n, '_', '-');
                const out = n;
                break :blk &out;
            },
        };
    }
};

/// A set of platforms.
pub const Platforms = std.EnumSet(Platform);

pub const Targets = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    source: Source,
    tags: []const Tag,
};

pub const Tag = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    source: Source,
    platforms: Platforms,

    /// The tag before it in the set that it's built on. Conditions that name that one hold for it too.
    base: ?u32 = null,

    /// With its base's, other than those it has its own of.
    attributes: []const Attribute = &.{},
};

pub const Variant = struct {
    platform: Platform,

    /// One tag index per target set.
    tags: []const u32,
};

/// A set of variants, one bit each.
pub const Variants = struct {
    words: []const u64,

    /// The condition as written, like `x86|V2..`, or empty.
    written: []const u8 = "",

    pub fn contains(v: Variants, i: usize) bool {
        return (v.words[i / 64] >> @intCast(i % 64)) & 1 != 0;
    }

    pub fn count(v: Variants) usize {
        var n: usize = 0;
        for (v.words) |w| n += @popCount(w);
        return n;
    }
};

/// What an attribute can go on.
pub const Place = enum {
    @"struct",
    @"union",
    bitfield,
    @"enum",
    @"error",
    member,
    @"opaque",
    alias,
    thin,
    @"const",
    field,
    @"fn",
    method,
    param,
    static,
    trait,
    attribute,
    namespace,
    code,

    /// A tag in a target set.
    tag,
};

pub const Places = std.EnumSet(Place);

/// A `namespace` block, or a whole file, which has no name.
pub const Namespace = struct {
    /// The full name.
    name: []const u8,

    doc: ?[]const u8 = null,
    source: Source,

    /// The one it's in, or null for a file.
    parent: ?u32 = null,

    only: Variants,
    attributes: []const Attribute = &.{},

    /// In the order they're written.
    decls: []const DeclId = &.{},

    code: []const Code = &.{},
};

/// A tool's code. Skry doesn't read it.
pub const Code = struct {
    language: []const u8,
    text: []const u8,

    /// Where its text starts.
    source: Source,

    doc: ?[]const u8 = null,

    /// Empty for a function's code, as the function has them.
    attributes: []const Attribute = &.{},

    only: Variants,
};

/// Who can use a declaration: everyone, its own library's files, or only its own file.
pub const Visibility = enum { public, internal, private };

pub const Decl = struct {
    /// The full name. Two files can each have a private one with the same name, and two libraries an internal one.
    name: []const u8,

    doc: ?[]const u8 = null,
    source: Source,
    visibility: Visibility = .public,

    /// Which variants it's on.
    only: Variants,

    attributes: []const Attribute = &.{},

    /// A generic's parameters. Only its instances have a layout.
    generics: []const Generic = &.{},

    /// The generic and arguments it was made from.
    instance: ?Instance = null,

    kind: Kind,

    /// Its type, if it is one.
    type: ?TypeId = null,

    /// The struct, union or opaque a function or static is in, like `Manager` for `Manager.give`.
    owner: ?DeclId = null,

    /// Its layout on each variant, or null where it isn't there.
    layout: []const ?Layout = &.{},

    /// A hash of it and all it uses. The same in every language. See `hash.zig`.
    hash: u64 = 0,

    pub const Kind = union(enum) {
        @"struct": Container,
        @"union": Container,
        bitfield: Container,
        @"enum": Enum,
        error_set: Enum,
        thin: Thin,
        alias: TypeId,
        @"opaque": Opaque,
        constant: Constant,
        function: Function,
        static: Static,
        trait: Trait,
        attribute: AttributeDecl,
        table: Table,
    };
};

/// A type known only behind a pointer.
pub const Opaque = struct {
    /// What it comes from, like `Component` for Unity's `Transform`. It has its base's functions too.
    base: ?TypeId = null,
};

pub const Generic = struct {
    name: []const u8,

    /// The number's type, like in `N: usize`. Null for a type.
    number: ?TypeId = null,

    /// `F: fn`, any function type: `*F` is a function pointer and `F` a fn value.
    function: bool = false,
};

pub const Instance = struct {
    of: DeclId,
    args: []const Arg,

    /// It uses another generic's parameters, so it has no layout.
    open: bool = false,

    pub const Arg = union(enum) {
        type: TypeId,
        number: u64,
    };
};

pub const Layout = struct {
    size: u64,
    alignment: u64,

    /// Fields on this platform, by offset.
    fields: []const Placed = &.{},

    /// Where a tagged union's payload starts.
    payload: u64 = 0,

    /// The packing a compiler needs to lay it out like this, if any.
    pack: ?u64 = null,

    /// Whether its alignment is above what its fields and base give it.
    raised: bool = false,

    /// Unused bytes after a struct's last field, or a union's biggest.
    gap: u64 = 0,
};

/// Where a field is. In bits, for a bitfield.
pub const Placed = struct {
    /// Index into the container's fields.
    field: u32,

    offset: u64,
    size: u64,

    /// The alignment it really has, which can be less than its type's.
    alignment: u64 = 1,

    /// Its type's normal alignment.
    natural: u64 = 1,

    /// Unused bytes before it, in a struct.
    gap: u64 = 0,

    /// Whether the gap is more than a compiler leaves, so it has to be written.
    padded: bool = false,

    /// Whether a compiler would align it higher, so it has to be written as bytes.
    bytes: bool = false,
};

pub const Container = struct {
    /// A struct's base, a bitfield's backing type or a union's tag.
    base: ?TypeId = null,

    fields: []const Field,

    /// An empty struct still takes a byte.
    pub fn isEmpty(c: Container) bool {
        return c.base == null and c.fields.len == 0;
    }
};

pub const Field = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    source: Source,

    /// Null for a union member with no value.
    type: ?TypeId,

    /// Width in bits, for a bitfield.
    width: ?u16 = null,

    /// The default value, if it has one.
    default: ?Value = null,

    only: Variants,
    attributes: []const Attribute = &.{},

    /// The attribute what it holds must have, if it's written `any Solver`. Its type uses `Skry.AnyStruct`.
    any: ?DeclId = null,
};

pub const Enum = struct {
    backing: TypeId,
    members: []const Member,

    pub const Member = struct {
        name: []const u8,
        doc: ?[]const u8 = null,
        source: Source,
        value: i128,
        only: Variants,
        attributes: []const Attribute = &.{},
    };
};

pub const Thin = struct {
    backing: TypeId,
};

pub const Constant = struct {
    type: TypeId,
    value: Value,
};

/// A constant or a default.
pub const Value = union(enum) {
    int: i128,
    float: f64,
    bool: bool,
    string: []const u8,
    null,

    /// An enum member's index.
    member: u32,

    name: Named,

    /// A struct's fields by name, or a list's items in order.
    fields: []const struct { name: []const u8, value: Value },

    items: []const Value,

    /// A union's member.
    case: Case,
};

/// A union's member by index, and what it holds.
pub const Case = struct {
    field: u32,
    value: ?*const Value = null,
};

/// Something named in an attribute, like `Transform.at.x`.
pub const Named = struct {
    decl: DeclId,

    /// The fields after the name, like `at.x`. Empty for the whole thing.
    fields: []const []const u8 = &.{},
};

pub const Function = struct {
    signature: Signature,
    found: Found,

    /// How a C++ member function is called where its result goes through a pointer after `this`. Null if nowhere.
    after: ?Signature = null,

    /// Its code, if it has any. If it's found too, the code's there to replace it.
    code: ?Code = null,

    /// The base's function it is, only in a unit from `inherited`.
    base: ?DeclId = null,
};

pub const Signature = struct {
    params: []const Param,
    ret: TypeId,

    /// How it gives a generic `T`, which goes through its last parameter.
    result: ?Result = null,

    variadic: bool = false,
    convention: Convention = .c,
};

/// How a function gives back a generic `T`.
pub const Result = enum {
    /// `T` or `E!T`.
    value,

    /// `?T` or `E!?T`. Set if it returns true.
    optional,
};

pub const Convention = enum {
    c,

    /// stdcall on 32-bit Windows, C everywhere else.
    system,

    stdcall,
    thiscall,
    fastcall,
    vectorcall,
};

/// How a function or static is found.
pub const Found = union(enum) {
    /// A library's export, linked or loaded on first use.
    @"export": Export,

    /// Found by the program, with a tool's `[Locates]` attribute. An index into its attributes.
    located: u32,

    /// Through its namespace's table.
    table: DeclId,

    /// In its object's own table, as a C++ class's virtual functions are.
    slot: Slot,

    /// Nothing to find, a tool makes it. Generators skip it.
    made,

    /// It gets or sets an opaque's field.
    field: Access,

    /// The binary's own, exported as this name. Generators write how to give it.
    entry: []const u8,

    /// The binary's own function, exported as this name. Generators write how to give it.
    given: []const u8,
};

/// A function in its object's table.
pub const Slot = struct {
    /// The index of its `[Slot]` in its attributes.
    attribute: u32,

    /// Its place in the table on `v`. Null if it isn't there.
    pub fn on(s: Slot, x: Decl, v: usize) ?u32 {
        return @intCast((x.attributes[s.attribute].arg(0, v) orelse return null).int);
    }
};

/// Whether `f` gives its result through a pointer after `this` on variant `v`.
pub fn isAfter(u: *const @This(), f: Function, v: usize) bool {
    return f.after != null and u.resultAfterSelf(f.signature.ret, v);
}

/// How `f` is called on variant `v`.
pub fn called(u: *const @This(), f: Function, v: usize) Signature {
    return if (u.isAfter(f, v)) f.after.? else f.signature;
}

/// How a function reaches an opaque's field.
pub const Access = struct {
    /// The static with the field's `FieldPlace`.
    place: DeclId,

    does: enum {
        gets,

        /// From its second parameter.
        sets,

        /// Gives a pointer to it, for an opaque in an opaque.
        points,
    },
};

/// A `[Loads(loader)]` namespace. Its functions are looked up by name.
pub const Table = struct {
    /// Takes a name and gives an address, like `vkGetDeviceProcAddr`.
    loader: DeclId,

    functions: []const DeclId,
};

pub const Export = struct {
    /// The export's name on each platform.
    names: []const Name,

    pub const Name = struct {
        /// The variants it's for, or null for the rest.
        when: ?Variants = null,

        library: []const u8,
        symbol: []const u8,
    };
};

pub const Param = struct {
    name: []const u8,
    type: TypeId,
    attributes: []const Attribute = &.{},

    /// A generic `T` by value, which is really passed by pointer.
    lent: bool = false,

    /// Only functions with code have defaults.
    default: ?Value = null,
};

pub const Static = struct {
    /// Void if it's only an address.
    type: TypeId,

    found: Found,

    /// What it starts as. Null if it's found.
    default: ?Value = null,

    /// A struct's `instance` or a field's place: `X()` is where it's found, null if it isn't.
    instance: bool = false,

    /// It's the table of the Virtual trait `type` is.
    table: bool = false,
};

pub const Trait = struct {
    bases: []const TypeId,
    functions: []const Method,
    dispatch: Dispatch = .object,

    /// A COM interface's id.
    iid: ?Guid = null,

    /// How many slots its table has, with its bases'. The first variant's, if they differ.
    slots: u32,

    /// How many it has on each variant, if they differ.
    slots_on: []const SlotOn = &.{},

    pub fn slotsOn(t: *const Trait, v: usize) u32 {
        return slotIn(t.slots_on, v) orelse t.slots;
    }

    pub const Dispatch = enum {
        /// Skry's own: a data pointer and a table pointer.
        object,

        /// A COM interface.
        com,

        /// A C++ class's table. Like COM without `IUnknown`.
        virtual,
    };

    pub const Method = struct {
        name: []const u8,
        doc: ?[]const u8 = null,
        source: Source,
        signature: Signature,
        only: Variants,
        attributes: []const Attribute = &.{},

        /// A generic function's types. The table's signature takes their ids, then `Skry.Any` for each.
        generics: []const OfType = &.{},

        /// The signature as the caller sees it.
        asked: ?Signature = null,

        /// Its place in the table. The first it has, if they differ.
        slot: u32,

        /// Its place on each variant, if they differ.
        slot_on: []const SlotOn = &.{},

        /// Takes no object, like a root API's functions.
        static: bool = false,

        /// The index of its async version, if it has `[Parks]`.
        async_version: ?u32 = null,

        /// The index of the function this is the async version of.
        async_of: ?u32 = null,

        /// What it gives if whoever implements the trait leaves it out. No items for nothing.
        default: ?Value = null,

        /// Its signature's hash, without the name.
        hash: u64 = 0,

        pub fn slotOn(m: *const Method, v: usize) u32 {
            return slotIn(m.slot_on, v) orelse m.slot;
        }
    };

    /// A place in a table, or how many there are, on some variants.
    pub const SlotOn = struct { when: Variants, slot: u32 };

    fn slotIn(on: []const SlotOn, v: usize) ?u32 {
        return for (on) |s| {
            if (s.when.contains(v)) break s.slot;
        } else null;
    }
};

/// A type parameter of a generic function.
pub const OfType = struct {
    name: []const u8,
    can_be: CanBe,

    pub const CanBe = enum {
        /// Any named type that isn't a trait.
        any,

        @"struct",
        trait,

        /// Any function type. The table takes its `FnShape` in place of its `TypeId`.
        @"fn",
    };
};

pub const Guid = struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    /// Like `00000000-0000-0000-C000-000000000046`.
    pub fn parse(text: []const u8) ?Guid {
        if (text.len != 36) return null;
        for ([_]usize{ 8, 13, 18, 23 }) |i| if (text[i] != '-') return null;
        var g: Guid = .{
            .data1 = std.fmt.parseInt(u32, text[0..8], 16) catch return null,
            .data2 = std.fmt.parseInt(u16, text[9..13], 16) catch return null,
            .data3 = std.fmt.parseInt(u16, text[14..18], 16) catch return null,
            .data4 = undefined,
        };
        for (&g.data4, 0..) |*b, i| {
            const at = if (i < 2) 19 + 2 * i else 24 + 2 * (i - 2);
            b.* = std.fmt.parseInt(u8, text[at..][0..2], 16) catch return null;
        }
        return g;
    }
};

/// An attribute's declaration.
pub const AttributeDecl = struct {
    fields: []const Field,

    /// What it can go on. Anything, without an `On`.
    on: Places = .full,

    /// The attributes it can go inside, like `Sig` in `At(Sig("48 8B"))`.
    within: []const DeclId = &.{},

    /// How each field is written. Empty if they're all plain values.
    forms: []const Form = &.{},

    /// Whether it finds what it's on at run time. On a struct, it finds its one `instance`.
    locates: bool = false,

    pub const Form = enum {
        value,

        /// An `expr`, given to the tool as text.
        expr,

        /// An attribute inside this one, given as text like `Offset(8)`.
        attribute,
    };

    pub fn form(a: *const AttributeDecl, field: usize) Form {
        return if (a.forms.len > 0) a.forms[field] else .value;
    }

    pub fn isLocator(a: *const AttributeDecl) bool {
        return a.locates;
    }
};

/// An attribute in use.
pub const Attribute = struct {
    decl: DeclId,
    source: Source,

    /// In the order written. Optional ones can be missing.
    args: []const Arg,

    pub const Arg = struct {
        /// Index into the declaration's fields.
        field: u32,

        /// The variants it's for, like `x86: 1`, or null for the rest.
        when: ?Variants = null,

        value: Value,
    };

    /// The value for field `field` on variant `v`, if there is one.
    pub fn arg(at: *const Attribute, field: u32, v: usize) ?Value {
        var rest: ?Value = null;
        for (at.args) |x| {
            if (x.field != field) continue;
            if (x.when) |w| {
                if (w.contains(v)) return x.value;
            } else rest = x.value;
        }
        return rest;
    }
};

pub const Type = union(enum) {
    void,
    bool,
    int: Int,
    float: u8,
    usize,
    isize,
    cstring,
    osstring,
    utf8,
    utf16,

    /// UTF-8 bytes and a length. Not zero-terminated.
    string,

    /// The name of a declaration or field. Only in attributes.
    name,

    pointer: Pointer,

    /// `?T`: null for pointers and such, else the value and a flag byte.
    optional: TypeId,

    array: Array,

    /// `[]T`: a pointer, then a count.
    slice: struct { child: TypeId, constant: bool = false },

    /// `E!T`: the payload, then the error, 0 for none.
    error_union: struct { set: TypeId, payload: TypeId },

    /// What a `*fn` points at.
    function: Signature,

    decl: DeclId,

    /// A generic's type parameter.
    param: struct { decl: DeclId, index: u32 },

    /// A generic function's type parameter.
    of: Of,

    pub const Of = struct { index: u32, can_be: OfType.CanBe };
    pub const Int = struct { signed: bool, bits: u8 };
};

pub const Array = struct {
    len: u64,
    child: TypeId,

    /// The number parameter that gives its length, like `[N]T`.
    len_param: ?u32 = null,

    /// The sibling field that gives its length, like `[count]T`. Takes no room inline.
    count: ?[]const u8 = null,
};

pub const Pointer = struct {
    child: TypeId,
    many: bool = false,
    constant: bool = false,
    @"volatile": bool = false,
};

pub fn decl(u: *const @This(), id: DeclId) *const Decl {
    return &u.decls[@backingInt(id)];
}

pub fn typeOf(u: *const @This(), id: TypeId) Type {
    return u.types[@backingInt(id)];
}

/// `t` without its aliases.
pub fn resolved(u: *const @This(), t: TypeId) Type {
    var at = u.typeOf(t);
    while (at == .decl) switch (u.decl(at.decl).kind) {
        .alias => |x| at = u.typeOf(x),
        else => break,
    };
    return at;
}

/// Whether `?T` is just a null `T`, with no flag.
pub fn nullable(u: *const @This(), t: TypeId) bool {
    return isNullable(u.decls, u.resolved(t));
}

/// `nullable`, of a resolved type.
pub fn isNullable(decls: []const Decl, t: Type) bool {
    return switch (t) {
        // A fn value is null if its table is
        .pointer, .cstring, .osstring, .string, .slice, .function => true,
        .decl => |d| switch (decls[@backingInt(d)].kind) {
            .trait => |x| x.dispatch == .object,
            else => false,
        },
        .of => |x| x.can_be == .trait or x.can_be == .@"fn",
        else => false,
    };
}

/// Whether a method returns `ret` through a pointer after `this`, as MSVC's do for structs.
pub fn resultAfterSelf(u: *const @This(), ret: TypeId, v: usize) bool {
    if (u.variants[v].platform.os() != .windows) return false;
    return switch (u.resolved(ret)) {
        .decl => |d| switch (u.decl(d).kind) {
            .@"struct", .@"union" => true,
            // A Skry trait object is two pointers
            .trait => |x| x.dispatch == .object,
            else => false,
        },
        .optional => |c| !u.nullable(c) or u.resultAfterSelf(c, v),
        .string, .slice, .error_union => true,
        else => false,
    };
}

pub const Mem = struct { size: u64, alignment: u64 };

/// `t`'s size and alignment on variant `v`.
pub fn mem(u: *const @This(), t: TypeId, v: usize) Mem {
    const ptr: u64 = u.variants[v].platform.pointerSize();
    return switch (u.typeOf(t)) {
        .bool, .utf8 => .{ .size = 1, .alignment = 1 },
        .utf16 => .{ .size = 2, .alignment = 2 },
        .int => |i| .{ .size = i.bits / 8, .alignment = i.bits / 8 },
        .float => |b| .{ .size = b / 8, .alignment = b / 8 },
        .usize, .isize, .cstring, .osstring, .pointer => .{ .size = ptr, .alignment = ptr },
        .string, .slice, .function => .{ .size = 2 * ptr, .alignment = ptr },
        .optional => |c| {
            const cm = u.mem(c, v);
            if (u.nullable(c)) return cm;
            return .{ .size = std.mem.alignForward(u64, cm.size + 1, cm.alignment), .alignment = cm.alignment };
        },
        .error_union => |eu| {
            const em = u.mem(eu.set, v);
            if (u.typeOf(eu.payload) == .void) return em;
            const pm = u.mem(eu.payload, v);
            const alignment = @max(pm.alignment, em.alignment);
            const err_at = std.mem.alignForward(u64, pm.size, em.alignment);
            return .{ .size = std.mem.alignForward(u64, err_at + em.size, alignment), .alignment = alignment };
        },
        .array => |arr| {
            const child = u.mem(arr.child, v);
            return .{ .size = arr.len * child.size, .alignment = child.alignment };
        },
        .decl => |d| switch (u.decl(d).kind) {
            .alias => |x| u.mem(x, v),
            .error_set => |e| u.mem(e.backing, v),
            // A data pointer and a table
            .trait => .{ .size = 2 * ptr, .alignment = ptr },
            else => {
                const lay = u.decl(d).layout[v].?;
                return .{ .size = lay.size, .alignment = lay.alignment };
            },
        },
        .void, .param, .of, .name => .{ .size = 0, .alignment = 1 },
    };
}

/// Writes `t` as Skry, with full names.
pub fn spell(u: *const @This(), w: *std.Io.Writer, t: TypeId) std.Io.Writer.Error!void {
    return spellOf(u.types, u.decls, w, t);
}

/// Like `spell`, for a unit that isn't finished.
pub fn spellOf(types: []const Type, decls: []const Decl, w: *std.Io.Writer, t: TypeId) std.Io.Writer.Error!void {
    switch (types[@backingInt(t)]) {
        .int => |i| try w.print("{c}{d}", .{ @as(u8, if (i.signed) 'i' else 'u'), i.bits }),
        .float => |bits| try w.print("f{d}", .{bits}),
        .pointer => |ptr| {
            try w.writeAll(if (ptr.many) "[*]" else "*");
            if (ptr.constant) try w.writeAll("const ");
            if (ptr.@"volatile") try w.writeAll("volatile ");
            try spellOf(types, decls, w, ptr.child);
        },
        .optional => |child| {
            try w.writeByte('?');
            try spellOf(types, decls, w, child);
        },
        .array => |arr| {
            if (arr.len_param) |i| try w.print("[#{d}]", .{i}) else if (arr.count) |n| try w.print("[{s}]", .{n}) else try w.print("[{d}]", .{arr.len});
            try spellOf(types, decls, w, arr.child);
        },
        .slice => |sl| {
            try w.writeAll(if (sl.constant) "[]const " else "[]");
            try spellOf(types, decls, w, sl.child);
        },
        .error_union => |eu| {
            try spellOf(types, decls, w, eu.set);
            try w.writeByte('!');
            try spellOf(types, decls, w, eu.payload);
        },
        .function => |f| {
            try w.writeAll("fn(");
            for (f.params, 0..) |param, i| {
                if (i > 0) try w.writeAll(", ");
                try spellOf(types, decls, w, param.type);
            }
            try w.writeAll(") ");
            try spellOf(types, decls, w, f.ret);
        },
        .decl => |d| try w.writeAll(decls[@backingInt(d)].name),
        .of => |x| try w.print("${d}", .{x.index}),
        .param => |param| try w.writeAll(decls[@backingInt(param.decl)].generics[param.index].name),
        else => |other| try w.writeAll(@tagName(other)),
    }
}

/// Its library, or null for the unit's own.
pub fn libraryOf(u: *const @This(), d: DeclId) ?u32 {
    return u.files[u.decl(d).source.file].library;
}

/// Whether it's one of Skry's own.
pub fn isSkry(u: *const @This(), d: DeclId) bool {
    const l = u.libraryOf(d) orelse return false;
    return l == u.libraries.len - 1;
}

/// Finds a declaration by its full name.
pub fn find(u: *const @This(), name: []const u8) ?DeclId {
    var found: ?DeclId = null;
    for (u.decls, 0..) |d, i| if (std.mem.eql(u8, d.name, name)) {
        found = @fromBackingInt(@intCast(i));
        // An attribute can have the same name
        if (d.kind != .attribute) break;
    }
    return found;
}

/// The struct named `name`, here or in a unit its finder knows. With a `hash`, it has to be the same.
pub fn findStruct(u: *const @This(), variant_: usize, name: []const u8, hash: ?u64) ?Struct {
    if (u.finder) |f| if (f.find(f.ctx, u, variant_, name, hash)) |x| return x;
    const d = u.decl(u.find(name) orelse return null);
    if (d.kind != .@"struct" or d.type == null or (hash != null and d.hash != hash.?)) return null;
    return .{ .unit = u, .variant = variant_, .type = d.type.? };
}

/// What a `Skry.Big` holds, if `t` is one.
pub fn bigOf(u: *const @This(), t: TypeId) ?TypeId {
    return switch (u.resolved(t)) {
        .decl => |d| u.bigIn(d),
        else => null,
    };
}

pub fn bigIn(u: *const @This(), d: DeclId) ?TypeId {
    const i = u.decl(d).instance orelse return null;
    return if (std.mem.eql(u8, u.decl(i.of).name, "Skry.Big")) i.args[0].type else null;
}

/// What a struct or opaque comes from. Null for a generic, whose bases' functions aren't its own.
pub fn baseOf(u: *const @This(), d: DeclId) ?DeclId {
    const x = u.decl(d);
    if (x.generics.len > 0 or x.instance != null) return null;
    const base = switch (x.kind) {
        .@"struct" => |s| s.base,
        .@"opaque" => |o| o.base,
        else => null,
    } orelse return null;
    return switch (u.typeOf(base)) {
        .decl => |b| b,
        else => null,
    };
}

/// Whether `d` is a type's function that takes it as `this`, so what comes from the type has it too.
pub fn isMember(u: *const @This(), d: DeclId) bool {
    const x = u.decl(d);
    if (x.owner == null or x.kind != .function) return false;
    const params = x.kind.function.signature.params;
    return params.len > 0 and std.mem.eql(u8, params[0].name, "this");
}

/// `of`'s function `name` that takes it as `this`, its own or its nearest base's.
pub fn memberOf(u: *const @This(), of: DeclId, name: []const u8) ?DeclId {
    var at: ?DeclId = of;
    while (at) |t| : (at = u.baseOf(t)) for (u.decls, 0..) |d, i| {
        if (d.owner == null or d.owner.? != t or !std.mem.endsWith(u8, d.name, name)) continue;
        const id: DeclId = @fromBackingInt(@intCast(i));
        if (d.name.len == u.decl(t).name.len + 1 + name.len and u.isMember(id)) return id;
    }
    return null;
}

/// The variant for `platform` and these tags.
pub fn variant(u: *const @This(), platform: Platform, tags: []const []const u8) ?usize {
    outer: for (u.variants, 0..) |v, i| {
        if (v.platform != platform) continue;
        for (v.tags, u.targets) |t, set| {
            const named = for (tags) |n| {
                if (std.mem.eql(u8, set.tags[t].name, n)) break true;
            } else false;
            if (!named) continue :outer;
        }
        return i;
    }
    return null;
}

/// The attribute `decl` on something, if it's there.
pub fn attribute(u: *const @This(), on: []const Attribute, name: []const u8) ?*const Attribute {
    for (on) |*a| if (std.mem.eql(u8, u.decl(a.decl).name, name)) return a;
    return null;
}

const tests = struct {
    test "a GUID from its text" {
        const g = Guid.parse("00000000-0000-0000-C000-000000000046").?;
        try std.testing.expectEqual(0, g.data1);
        try std.testing.expectEqual(0xC0, g.data4[0]);
        try std.testing.expectEqual(0x46, g.data4[7]);
        try std.testing.expectEqual(null, Guid.parse("not-a-guid"));
    }

    test "platform names" {
        try std.testing.expectEqualStrings("windows-x64", Platform.windows_x64.name());
        try std.testing.expectEqual(4, Platform.linux_x86.pointerSize());
    }
};

test {
    _ = tests;
}
