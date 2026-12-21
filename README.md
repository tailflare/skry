# Skry

[![CI](https://img.shields.io/github/actions/workflow/status/tailflare/skry/main_ci.yml?branch=main&label=CI)](https://github.com/tailflare/skry/actions/workflows/main_ci.yml)
[![License](https://img.shields.io/github/license/tailflare/skry)](https://github.com/tailflare/skry/blob/main/LICENSE)
[![Zig](https://img.shields.io/badge/dynamic/regex?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftailflare%2Fskry%2Fmain%2Fbuild.zig.zon&search=minimum_zig_version%5Cs%2A%3D%5Cs%2A%22%28%5B%5E%22%2B%5D%2B%29&replace=%241&label=zig&color=f7a41d&logo=zig&logoColor=white)](https://github.com/tailflare/skry/blob/main/build.zig.zon)

Describe an API once, and use it from Zig, C, C++, Rust and C#. It can share types with Slang shaders too.

```
namespace Example;

struct Point { x: f32, y: f32 }

[Export("example.dll")]
fn distance(a: Point, b: Point) f32;
```

```
skry zig example.zig example
skry c example.h example
```

`example` is a folder with its `.skry` and a `skry.json` naming it, `{ "name": "Example" }`.

Generated code is plain types and calls, with layouts checked when you build or run it. There's no runtime.

Early days, so expect breaking changes.

## Building

`zig build` makes the `skry` command, and `zig build test` runs the tests.

Windows, Vulkan, OpenGL and other system APIs are in [skry-libs](https://github.com/tailflare/skry-libs).

## License

MIT, see [LICENSE](LICENSE).

## AI Policy

Read the [AI policy](https://wraith.io/ai-policy) before you contribute.
