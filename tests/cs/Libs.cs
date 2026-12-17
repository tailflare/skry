// Checks a library's C# together with the one it uses.

using System;

static class Test
{
    static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    static unsafe int Main()
    {
        Shapes.Globals.CheckLayouts();
        Shapes.Globals.Span_Marks_CheckLayouts();
        Drawing.Globals.CheckLayouts();
        var line = new Drawing.Line { from = new Shapes.Point { x = 1, y = 2 }, to = new Shapes.Point { x = 3, y = 4 }, fill = Shapes.Fill.solid };
        var box = new Drawing.Box { span = new Shapes.Pair_i32 { first = 1, second = 2 }, corners = new Drawing.Pair_Point { first = line.from, second = line.to } };
        // Shapes' instance, not Drawing's own
        var span = new Shapes.Span { ends = box.span };
        // Drawing's own, in Shapes' namespace
        var arrow = new Shapes.Extra.Arrow { at = box.corners.first, size = (byte)span.ends.second };
        var names = new Shapes.Names();
        var index = new Drawing.Index { names = names.all, id = Shapes.IShape.IID };
        // One struct per fn type
        var hook = new Shapes.Hook();
        var painter = new Drawing.Painter { on = hook.on, done = hook.done, drawn = new Drawing.Fn_1u32void() };
        Shapes.Fn_1Pointvoid on = painter.on;
        Skry.Fn_0void done = painter.done;
        Check(on.IsNull && done.IsNull && painter.drawn.IsNull, "fn values");
        Check(arrow.size == 2 && line.from.y == 2 && index.id.data1 == 0x6B0E3F4A, "libs");
        // Drawing's text, through its embed
        nuint len = 0;
        var bytes = ((delegate* unmanaged[Cdecl]<nuint*, byte*>)&drawing_unit.Find)(&len);
        Check(len > 100 && *bytes == 1, "embed");
        return 0;
    }
}
