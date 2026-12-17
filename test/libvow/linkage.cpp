// Calls vow through vow.h from C++, so the link fails if vow.h declares its
// functions without C linkage.
#include <vow.h>

extern "C" int vow_test_fd_from_cpp(const struct vow *vow)
{
    return vow_fd(vow);
}
