/* The one translation unit that compiles minih264's implementation. Kept apart from
 * minimp4's because both headers define internal static helpers named nal_put_esc. */
#define H264E_MAX_THREADS 0
#define H264E_SVC_API 1
#define MINIH264_IMPLEMENTATION
#include "minih264/minih264e.h"
