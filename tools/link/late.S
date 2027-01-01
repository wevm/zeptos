// The system functions that a library finds at their first call, on Apple silicon. tools/library.sh sends Blood's calls
// of the names below here. A name belongs here if most runs never call it and Zig's own code does not name it.
#define LATE(name) l_zeptoscore.late.name
#include "late.h"

// A host may start threads and change its environment at any time. Blood's runtime
// reads no environment in a threaded, setuid one, and registers no exit handler.
entry pthread_is_threaded_np
  mov w0, #1
  ret
entry issetugid
  mov w0, #1
  ret

// The runtime looks for `__asan_init`, which takes a search of every library in the process, and then clears the error
// of a search that failed.
entry dlsym
  ldr w16, [x1]
  mov w17, #0x5f5f
  movk w17, #0x7361, lsl #16
  cmp w16, w17
  b.eq 1f
  b _dlsym
1:
  mov x0, #0
  ret
entry dlerror
  mov x0, #0
  ret

// Zig's code names `arc4random_buf` already, and it cannot fail.
entry CCRandomGenerateBytes
  stp x29, x30, [sp, #-16]!
  bl _arc4random_buf
  mov w0, #0
  ldp x29, x30, [sp], #16
  ret

// Each call of Blood saves the registers that a trap restores. The system's pair also signs the pointers it saves, which
// takes longer. Blood's buffer has 192 bytes.
entry _setjmp
  stp x19, x20, [x0]
  stp x21, x22, [x0, #16]
  stp x23, x24, [x0, #32]
  stp x25, x26, [x0, #48]
  stp x27, x28, [x0, #64]
  stp x29, x30, [x0, #80]
  mov x1, sp
  str x1, [x0, #96]
  stp d8, d9, [x0, #104]
  stp d10, d11, [x0, #120]
  stp d12, d13, [x0, #136]
  stp d14, d15, [x0, #152]
  mov w0, #0
  ret
entry _longjmp
  ldp x19, x20, [x0]
  ldp x21, x22, [x0, #16]
  ldp x23, x24, [x0, #32]
  ldp x25, x26, [x0, #48]
  ldp x27, x28, [x0, #64]
  ldp x29, x30, [x0, #80]
  ldr x2, [x0, #96]
  mov sp, x2
  ldp d8, d9, [x0, #104]
  ldp d10, d11, [x0, #120]
  ldp d12, d13, [x0, #136]
  ldp d14, d15, [x0, #152]
  cmp w1, #0
  csinc w0, w1, wzr, ne
  ret

late _exit
late _NSGetEnviron
late _NSGetMachExecuteHeader
late _tlv_atexit
late atexit
late calloc
late clock_gettime_nsec_np
late close
late dladdr
late dlopen
late dprintf
late fprintf
late getpagesize
late getppid
late kevent64
late memchr
late mprotect
late os_sync_wait_on_address
late os_sync_wake_by_address_all
late posix_memalign
late pthread_atfork
late pthread_cond_broadcast
late pthread_cond_timedwait_relative_np
late pthread_cond_wait
late pthread_key_create
late pthread_main_np
late pthread_mutex_lock
late pthread_mutex_unlock
late pthread_setspecific
late realloc
late snprintf
late sysctl
late write

.subsections_via_symbols
