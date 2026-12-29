//! Skry, from syntax to generators.

pub const Ast = @import("syntax/Ast.zig");
pub const lex = @import("syntax/lex.zig");
const parser = @import("syntax/parse.zig");

pub const parse = parser.parse;
pub const Error = parser.Error;
pub const Diagnostic = parser.Diagnostic;
pub const Location = lex.Location;
pub const location = lex.location;

/// A checked unit. It's what generators and the JSON read.
pub const Unit = @import("Unit.zig");

const checker = @import("check/check.zig");
pub const check = checker.check;
pub const CheckInput = checker.Input;
pub const hasShared = checker.hasShared;
pub const CheckDiagnostic = checker.Diagnostic;
pub const CheckOptions = checker.Options;

/// A library a unit uses, by its unit.
pub const CheckLibrary = checker.Library;

/// Which libraries can't be used together, and why.
pub const conflicts = checker.conflicts;

/// A library as it'd be if it was built with those here now.
pub const rebuilt = checker.rebuilt;

/// Skry's own declarations as a unit.
pub const skryUnit = checker.skryUnit;

/// For a problem that isn't about a file.
pub const no_file = checker.no_file;

/// The platforms a name like `x64`, `windows` or `linux-x64` means, or null.
pub const platformsNamed = @import("check/targets.zig").platformsNamed;

/// Skry's own declarations, imported into every unit.
pub const prelude = checker.prelude;

/// A unit as JSON.
pub const json = @import("json.zig");

/// A library's unit as `.skb`, without the declarations of those it uses.
pub const skb = @import("skb.zig");

/// Which libraries get linked.
pub const Linked = @import("gen/shared.zig").Linked;

/// C headers.
pub const c = @import("gen/c.zig");

/// Zig files.
pub const zig = @import("gen/zig.zig");

/// A Zig program that writes a program's own types as Skry.
pub const reflect = @import("gen/reflect.zig");

/// C++ headers.
pub const cpp = @import("gen/cpp.zig");

/// Rust crates.
pub const rust = @import("gen/rust.zig");

pub const cs = @import("gen/cs.zig");

/// Slang, for types shared with shaders.
pub const slang = @import("gen/slang.zig");

/// How declarations get their hashes.
pub const hash = @import("hash.zig");

/// A unit with bases' functions on the types that come from them, as generators write it.
pub const inherited = @import("inherit.zig").inherited;

/// What changed between two units, and whether old code still works.
pub const compat = @import("compat.zig");

const runner = @import("run.zig");

/// What the `skry` command does, for other tools to use.
pub const Run = runner.Run;
pub const Output = runner.Output;
pub const As = runner.As;
pub const Problem = runner.Problem;
pub const RunError = runner.Error;
pub const run = runner.run;
pub const text = runner.text;
pub const unitOf = runner.unitOf;
pub const units = runner.units;
pub const write = runner.write;

/// A library's files and the libraries it uses.
pub const library = @import("library.zig");

test {
    _ = lex;
    _ = parser;
    _ = Unit;
    _ = @import("check/values.zig");
    _ = @import("check/attributes.zig");
    _ = @import("check/layout.zig");
    _ = @import("check/calls.zig");
    _ = @import("check/generics.zig");
    _ = json;
    _ = skb;
    _ = hash;
    _ = compat;
    _ = @import("inherit.zig");
    _ = c;
    _ = zig;
    _ = @import("gen/shared.zig");
    _ = @import("gen/Scope.zig");
    _ = slang;
    _ = runner;
    _ = library;
    _ = @import("check/targets.zig");
    _ = @import("check/tests.zig");
}
