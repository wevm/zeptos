; The module that `link --self-test` edits, links, and runs.
target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-unknown"

; Records a failed check before it stops.
@record = internal global i32 0
define hidden void @__blood_trap_test(ptr readonly captures(address_is_null) %site) local_unnamed_addr #1 {
  store volatile i32 1, ptr @record
  call void @llvm.trap()
  unreachable
}

define i32 @checked(i32 %a) {
entry:
  %bad = icmp ugt i32 %a, 9
  br i1 %bad, label %stop, label %go

stop:
  call void @__blood_trap_test(ptr null) #1
  unreachable

go:
  %recorded = load volatile i32, ptr @record
  ret i32 %recorded
}

@freed = internal global i64 0

define hidden fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1 {
  %old = load i64, ptr @freed
  %new = add i64 %old, %pointer
  store i64 %new, ptr @freed
  ret void
}

; Frees a buffer that has a capacity, and returns the sum of the pointers freed so far.
define i64 @dropped(i64 %pointer, i64 %capacity) {
entry:
  %big = icmp ugt i64 %pointer, 100
  br i1 %big, label %out, label %test

test:                                             ; preds = %entry
  %empty = icmp eq i64 %capacity, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %test
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1
  br label %out

out:                                              ; preds = %free, %test, %entry
  %scale = phi i64 [ 0, %entry ], [ 1, %free ], [ 1, %test ]
  %sum = load i64, ptr @freed
  %scaled = mul i64 %sum, %scale
  ret i64 %scaled
}

; A value after the drop tells whether it ran, so this one stays as it is.
define i64 @told(i64 %pointer, i64 %capacity) {
entry:
  %empty = icmp eq i64 %capacity, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %entry
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %pointer) #1
  br label %out

out:                                              ; preds = %free, %entry
  %ran = phi i64 [ 1, %free ], [ 0, %entry ]
  ret i64 %ran
}

; The same, for a pointer and a capacity in one header.
define i64 @dropped_header(i64 %pointer, i64 %capacity) {
entry:
  %header = alloca [24 x i8], align 8
  store i64 %pointer, ptr %header, align 8
  %place = getelementptr inbounds nuw i8, ptr %header, i32 16
  store i64 %capacity, ptr %place, align 8
  br label %test

test:                                             ; preds = %entry
  %held = load i64, ptr %place, align 8
  %empty = icmp eq i64 %held, 0
  br i1 %empty, label %out, label %free

free:                                             ; preds = %test
  %old = load ptr, ptr %header, align 8
  %address = ptrtoint ptr %old to i32
  %wide = zext i32 %address to i64
  tail call fastcc void @"blood$std.rt.buf_free_sized$0"(i64 %wide) #1
  br label %out

out:                                              ; preds = %free, %test
  %sum = load i64, ptr @freed
  ret i64 %sum
}

attributes #1 = { noinline nounwind }
