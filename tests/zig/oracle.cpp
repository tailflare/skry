// calls.skry's ICounter and Shape as C++ classes, always built for MSVC's ABI.

using size_t = decltype(sizeof 0);
inline void *operator new(size_t, void *at) noexcept { return at; }

// MSVC's CRT has this for code with floats, and a gnu build doesn't
extern "C" __declspec(selectany) int _fltused = 0;

struct Span {
    unsigned lo, hi;
};

#if defined(__i386__)
#define SYSTEM __stdcall
#else
#define SYSTEM
#endif

struct Counter {
    unsigned refs = 1, sum = 0;
    virtual long SYSTEM QueryInterface(const void *, void **out) { *out = this; return 0; }
    virtual unsigned SYSTEM AddRef() { return ++refs; }
    virtual unsigned SYSTEM Release() { return --refs; }
    virtual unsigned SYSTEM add(unsigned n) { return sum += n; }
    virtual void SYSTEM gap() {}
    virtual unsigned SYSTEM total() { return sum; }
    virtual Span SYSTEM range() { return {refs, sum}; }
    virtual Span *SYSTEM span() { return sum ? reinterpret_cast<Span *>(&refs) : nullptr; }
};

struct Square {
    float side;
    explicit Square(float s) : side(s) {}
    virtual void destroy() { side = 0; }
    virtual void gap() {}
    virtual float area(float scale) { return side * side * scale; }
    virtual Span bounds() { return {0, unsigned(side)}; }
};

// Exported when it's built as its own library, for C# to load
#ifdef SKRY_ORACLE_DLL
#define EXPORT __declspec(dllexport)
#else
#define EXPORT
#endif

extern "C" EXPORT void *skry_oracle_counter(void *at) { return new (at) Counter(); }
extern "C" EXPORT void *skry_oracle_square(void *at, float side) { return new (at) Square(side); }
