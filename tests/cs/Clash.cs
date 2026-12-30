// Checks that clash.skry's names compile and its layouts are right.

static class Test
{
    static int Main()
    {
        Clash.Globals.CheckLayouts();
        return 0;
    }
}

namespace Clash
{
    public static partial class Entry
    {
        public static partial float degrees(float radians) => radians * 180;

        public static partial float radians(float degrees, float radians) => degrees * radians;
    }
}
