// What late.S and bindings/zig/cli/late.S share: `late NAME` defines an entry that finds a system function at its first
// call, and `entry NAME` starts one that answers by itself. LATE(NAME) is the symbol that an entry defines.
//
// A Mac looks up every function that a program names before the program starts, at 1.8 us for each, also one that no run
// calls. A late entry jumps to the function that an earlier call found, or finds it, and leaves every argument in place.
// The first call takes about 3 us.

.macro late symbol
  .zerofill __DATA, __bss, l_found.\symbol, 8, 3
  .section __TEXT, __cstring, cstring_literals
l_text.\symbol:
  .asciz "\symbol"
  .text
  .p2align 2
  .globl LATE(_\symbol)
  .private_extern LATE(_\symbol)
LATE(_\symbol):
  adrp x16, l_found.\symbol@PAGE
  ldr x16, [x16, l_found.\symbol@PAGEOFF]
  cbz x16, 1f
  br x16
1:
  adrp x16, l_found.\symbol@PAGE
  add x16, x16, l_found.\symbol@PAGEOFF
  adrp x17, l_text.\symbol@PAGE
  add x17, x17, l_text.\symbol@PAGEOFF
  b l_late_find
.endm

  .text
  .p2align 2
l_late_find:
  stp x29, x30, [sp, #-224]!
  mov x29, sp
  stp x0, x1, [sp, #16]
  stp x2, x3, [sp, #32]
  stp x4, x5, [sp, #48]
  stp x6, x7, [sp, #64]
  stp x8, x16, [sp, #80]
  stp q0, q1, [sp, #96]
  stp q2, q3, [sp, #128]
  stp q4, q5, [sp, #160]
  stp q6, q7, [sp, #192]
  // RTLD_DEFAULT.
  mov x0, #-2
  mov x1, x17
  bl _dlsym
  cbz x0, 2f
  ldp x8, x16, [sp, #80]
  str x0, [x16]
  mov x16, x0
  ldp x0, x1, [sp, #16]
  ldp x2, x3, [sp, #32]
  ldp x4, x5, [sp, #48]
  ldp x6, x7, [sp, #64]
  ldp q0, q1, [sp, #96]
  ldp q2, q3, [sp, #128]
  ldp q4, q5, [sp, #160]
  ldp q6, q7, [sp, #192]
  ldp x29, x30, [sp], #224
  br x16
2:
  brk #1

.macro entry symbol
  .text
  .p2align 2
  .globl LATE(_\symbol)
  .private_extern LATE(_\symbol)
LATE(_\symbol):
.endm
