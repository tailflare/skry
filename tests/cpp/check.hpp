// Checks for the C++ tests. A failed one prints its line, and the test fails at the end.
#pragma once

#include <cstdio>

inline int failed;

#define CHECK(c) \
    do { \
        if (!(c)) { \
            std::fprintf(stderr, "failed: %s, line %d\n", #c, __LINE__); \
            failed = 1; \
        } \
    } while (0)

inline int done() {
    if (!failed) std::puts("ok");
    return failed;
}
