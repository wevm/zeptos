// The system functions that a library finds at their first call, on Apple silicon. tools/library.sh sends Blood's calls
// of the names below here, and tools/zembed.sh those of Zembed's library. A name belongs here if a plain turn does not
// call it and Zig's own code does not name it.
// The handler of a trap runs on a signal, where a lookup could block, so `_longjmp`, `write` and `_exit` stay out.
#define LATE(name) l_zeptoscore.late.name
#include "late.h"

late _NSGetMachExecuteHeader
late _tlv_atexit
late atexit
late clock_gettime_nsec_np
late close
late dladdr
late dlopen
late dprintf
late fprintf
late getpagesize
late getppid
late kevent64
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
late snprintf
late sysctl

.subsections_via_symbols
