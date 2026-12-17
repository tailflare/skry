// Checks that clash.skry's names compile and its layouts are right.

static class Test
{
    static int Main()
    {
        Clash.Globals.CheckLayouts();
        return 0;
    }
}
