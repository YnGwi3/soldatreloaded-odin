/* The one translation unit that compiles minimp4's implementation. Kept apart from
 * minih264's because both headers define internal static helpers named nal_put_esc. */
#define MINIMP4_IMPLEMENTATION
#include "minimp4/minimp4.h"
