/* A C file in the same program as located.cpp, as a C++ library can have. */

#include "located.h"

void set_from_c(void *context, Located_Sig_locator locate) { Located_Sig_set_locator(context, locate); }

int32_t twice_from_c(int32_t n) { return Located_twice(n); }
