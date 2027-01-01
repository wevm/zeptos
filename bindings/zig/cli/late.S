// The system functions that `zeptos` finds at their first call, on Apple silicon. A plain turn calls none of them, and none
// runs in a signal handler or between a fork and an exec.
#define LATE(name) name
#include "../../../tools/link/late.h"

late accept
late bind
late clock_getres
late fchmod
late fchmodat
late fchown
late fcopyfile
late futimens
late gethostname
late getrlimit
late if_nametoindex
late linkat
late listen
late readv
late renameatx_np
late sendfile
late setrlimit
late shutdown
late socketpair
late symlinkat
late tcflush
late utimensat

.subsections_via_symbols
