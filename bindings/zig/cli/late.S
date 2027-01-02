// The system functions that `zeptos` finds at their first call, on Apple silicon: its own, and those that Zembed's library
// names. A plain turn calls none of
// them, and no signal handler does.
#define LATE(name) name
#include "../../../tools/link/late.h"

late _NSGetMachExecuteHeader
late _tlv_atexit
late accept
late atexit
late bind
late clock_getres
late clock_gettime_nsec_np
late close
late dladdr
late dlopen
late dprintf
late fchmod
late fchmodat
late fchown
late fcopyfile
late fprintf
late futimens
late gethostname
late getpagesize
late getppid
late getrlimit
late if_nametoindex
late kevent64
late linkat
late listen
late mprotect
late os_sync_wait_on_address
late pthread_atfork
late pthread_cond_broadcast
late pthread_cond_timedwait_relative_np
late pthread_cond_wait
late pthread_key_create
late pthread_mutex_lock
late pthread_mutex_unlock
late pthread_setspecific
late readv
late renameatx_np
late sendfile
late setrlimit
late shutdown
late snprintf
late socketpair
late symlinkat
late sysctl
late tcflush
late utimensat

.subsections_via_symbols
