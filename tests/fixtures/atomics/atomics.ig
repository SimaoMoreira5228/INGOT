func @i64_all(%x: i64) -> i64 {
entry:
  %slot = alloca.i64, align 8
  %c10 = const.i64 10
  %bad = const.i64 99
  atomic.store.i64 %slot, %c10, ordering release, align 8
  %old_add = atomic.rmw.add.i64 %slot, %x, ordering acq_rel, align 8
  %old_sub = atomic.rmw.sub.i64 %slot, %x, ordering seq_cst, align 8
  %old_xor = atomic.rmw.xor.i64 %slot, %x, ordering relaxed, align 8
  %old_or = atomic.rmw.or.i64 %slot, %x, ordering acquire, align 8
  %old_and = atomic.rmw.and.i64 %slot, %x, ordering release, align 8
  %old_xchg = atomic.rmw.xchg.i64 %slot, %x, ordering acq_rel, align 8
  %load = atomic.load.i64 %slot, ordering seq_cst, align 8
  %cx1 = atomic.cmpxchg.i64 %slot, %x, %c10, ordering seq_cst, failure acquire, align 8
  %cx2 = atomic.cmpxchg.i64 %slot, %bad, %x, ordering release, failure relaxed, align 8
  %final = atomic.load.i64 %slot, ordering relaxed, align 8
  fence.acquire
  fence.release
  fence.acq_rel
  fence.seq_cst
  %s1 = add.i64 %old_add, %old_sub
  %s2 = add.i64 %s1, %old_xor
  %s3 = add.i64 %s2, %old_or
  %s4 = add.i64 %s3, %old_and
  %s5 = add.i64 %s4, %old_xchg
  %s6 = add.i64 %s5, %load
  %s7 = add.i64 %s6, %cx1
  %s8 = add.i64 %s7, %cx2
  %s9 = add.i64 %s8, %final
  ret %s9
}

func @i32_all(%x: i32) -> i32 {
entry:
  %slot = alloca.i32, align 4
  %c10 = const.i32 10
  %bad = const.i32 99
  atomic.store.i32 %slot, %c10, ordering release, align 4
  %old_add = atomic.rmw.add.i32 %slot, %x, ordering acq_rel, align 4
  %old_sub = atomic.rmw.sub.i32 %slot, %x, ordering seq_cst, align 4
  %old_xor = atomic.rmw.xor.i32 %slot, %x, ordering relaxed, align 4
  %old_or = atomic.rmw.or.i32 %slot, %x, ordering acquire, align 4
  %old_and = atomic.rmw.and.i32 %slot, %x, ordering release, align 4
  %old_xchg = atomic.rmw.xchg.i32 %slot, %x, ordering acq_rel, align 4
  %load = atomic.load.i32 %slot, ordering seq_cst, align 4
  %cx1 = atomic.cmpxchg.i32 %slot, %x, %c10, ordering seq_cst, failure acquire, align 4
  %cx2 = atomic.cmpxchg.i32 %slot, %bad, %x, ordering release, failure relaxed, align 4
  %final = atomic.load.i32 %slot, ordering relaxed, align 4
  fence.acquire
  fence.release
  fence.acq_rel
  fence.seq_cst
  %s1 = add.i32 %old_add, %old_sub
  %s2 = add.i32 %s1, %old_xor
  %s3 = add.i32 %s2, %old_or
  %s4 = add.i32 %s3, %old_and
  %s5 = add.i32 %s4, %old_xchg
  %s6 = add.i32 %s5, %load
  %s7 = add.i32 %s6, %cx1
  %s8 = add.i32 %s7, %cx2
  %s9 = add.i32 %s8, %final
  ret %s9
}

func @i16_all(%x: i16) -> i16 {
entry:
  %slot = alloca.i16, align 2
  %c10 = const.i16 10
  %bad = const.i16 99
  atomic.store.i16 %slot, %c10, ordering release, align 2
  %old_add = atomic.rmw.add.i16 %slot, %x, ordering acq_rel, align 2
  %old_sub = atomic.rmw.sub.i16 %slot, %x, ordering seq_cst, align 2
  %old_xor = atomic.rmw.xor.i16 %slot, %x, ordering relaxed, align 2
  %old_or = atomic.rmw.or.i16 %slot, %x, ordering acquire, align 2
  %old_and = atomic.rmw.and.i16 %slot, %x, ordering release, align 2
  %old_xchg = atomic.rmw.xchg.i16 %slot, %x, ordering acq_rel, align 2
  %load = atomic.load.i16 %slot, ordering seq_cst, align 2
  %cx1 = atomic.cmpxchg.i16 %slot, %x, %c10, ordering seq_cst, failure acquire, align 2
  %cx2 = atomic.cmpxchg.i16 %slot, %bad, %x, ordering release, failure relaxed, align 2
  %final = atomic.load.i16 %slot, ordering relaxed, align 2
  fence.acquire
  fence.release
  fence.acq_rel
  fence.seq_cst
  %s1 = add.i16 %old_add, %old_sub
  %s2 = add.i16 %s1, %old_xor
  %s3 = add.i16 %s2, %old_or
  %s4 = add.i16 %s3, %old_and
  %s5 = add.i16 %s4, %old_xchg
  %s6 = add.i16 %s5, %load
  %s7 = add.i16 %s6, %cx1
  %s8 = add.i16 %s7, %cx2
  %s9 = add.i16 %s8, %final
  ret %s9
}

func @i8_all(%x: i8) -> i8 {
entry:
  %slot = alloca.i8, align 1
  %c10 = const.i8 10
  %bad = const.i8 99
  atomic.store.i8 %slot, %c10, ordering release, align 1
  %old_add = atomic.rmw.add.i8 %slot, %x, ordering acq_rel, align 1
  %old_sub = atomic.rmw.sub.i8 %slot, %x, ordering seq_cst, align 1
  %old_xor = atomic.rmw.xor.i8 %slot, %x, ordering relaxed, align 1
  %old_or = atomic.rmw.or.i8 %slot, %x, ordering acquire, align 1
  %old_and = atomic.rmw.and.i8 %slot, %x, ordering release, align 1
  %old_xchg = atomic.rmw.xchg.i8 %slot, %x, ordering acq_rel, align 1
  %load = atomic.load.i8 %slot, ordering seq_cst, align 1
  %cx1 = atomic.cmpxchg.i8 %slot, %x, %c10, ordering seq_cst, failure acquire, align 1
  %cx2 = atomic.cmpxchg.i8 %slot, %bad, %x, ordering release, failure relaxed, align 1
  %final = atomic.load.i8 %slot, ordering relaxed, align 1
  fence.acquire
  fence.release
  fence.acq_rel
  fence.seq_cst
  %s1 = add.i8 %old_add, %old_sub
  %s2 = add.i8 %s1, %old_xor
  %s3 = add.i8 %s2, %old_or
  %s4 = add.i8 %s3, %old_and
  %s5 = add.i8 %s4, %old_xchg
  %s6 = add.i8 %s5, %load
  %s7 = add.i8 %s6, %cx1
  %s8 = add.i8 %s7, %cx2
  %s9 = add.i8 %s8, %final
  ret %s9
}
func @ptr_ops(%p: ptr, %a: ptr, %b: ptr) -> i64 {
entry:
  atomic.store.ptr %p, %a, ordering release, align 8
  %old = atomic.cmpxchg.ptr %p, %a, %b, ordering acq_rel, failure acquire, align 8
  %same = icmp.eq.ptr %old, %a
  %cur = atomic.load.ptr %p, ordering acquire, align 8
  %eq = icmp.eq.ptr %cur, %b
  %a64 = zext.i1.i64 %same
  %b64 = zext.i1.i64 %eq
  %sum = add.i64 %a64, %b64
  ret %sum
}
