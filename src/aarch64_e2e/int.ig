global @g64: i64 = 7
global @g32: i32 = 10

func @i64ops(%a: i64, %b: i64) -> i64 {
entry:
  %s = add.i64 %a, %b
  %d = sub.i64 %s, %b
  %m = mul.i64 %d, %b
  %q = sdiv.i64 %m, %b
  %r = srem.i64 %m, %b
  %u = urem.i64 %a, %b
  %v = xor.i64 %q, %r
  %w = add.i64 %v, %u
  ret %w
}

func @udiv_i32(%a: i32, %b: i32) -> i32 {
entry:
  %q = udiv.i32 %a, %b
  %r = urem.i32 %a, %b
  %s = add.i32 %q, %r
  ret %s
}

func @sdiv_i32(%a: i32, %b: i32) -> i32 {
entry:
  %q = sdiv.i32 %a, %b
  %r = srem.i32 %a, %b
  %s = sub.i32 %q, %r
  ret %s
}

func @ops_i8(%a: i8, %b: i8) -> i8 {
entry:
  %x = add.i8 %a, %b
  %y = mul.i8 %x, %b
  %z = xor.i8 %y, %a
  %w = sub.i8 %z, %b
  ret %w
}

func @sdiv_i8(%a: i8, %b: i8) -> i8 {
entry:
  %q = sdiv.i8 %a, %b
  %r = srem.i8 %a, %b
  %s = add.i8 %q, %r
  ret %s
}

func @ops_i16(%a: i16, %b: i16) -> i16 {
entry:
  %x = sub.i16 %a, %b
  %y = mul.i16 %x, %b
  %z = or.i16 %y, %a
  ret %z
}

func @shift_i16(%a: i16, %b: i16) -> i16 {
entry:
  %s = shl.i16 %a, %b
  %l = lshr.i16 %s, 2
  %r = ashr.i16 %l, %b
  ret %r
}

func @shift_i64(%a: i64, %b: i64) -> i64 {
entry:
  %s = shl.i64 %a, %b
  %l = lshr.i64 %s, 1
  %r = ashr.i64 %l, %b
  ret %r
}

func @cast_round(%a: i64) -> i64 {
entry:
  %t = trunc.i16 %a
  %s = sext.i64 %t
  %z = zext.i64 %t
  %d = sub.i64 %z, %s
  ret %d
}

func @signed_cmp_i8(%a: i8, %b: i8) -> i64 {
entry:
  %lt = icmp.slt.i8 %a, %b
  %lt64 = zext.i64 %lt
  %gt = icmp.sgt.i8 %a, %b
  %gt64 = zext.i64 %gt
  %sh = shl.i64 %gt64, 1
  %r = or.i64 %lt64, %sh
  ret %r
}

func @unsigned_cmp_i32(%a: i32, %b: i32) -> i64 {
entry:
  %lt = icmp.ult.i32 %a, %b
  %eq = icmp.eq.i32 %a, %b
  %le = icmp.ule.i32 %a, %b
  %lt64 = zext.i64 %lt
  %eq64 = zext.i64 %eq
  %le64 = zext.i64 %le
  %s1 = shl.i64 %eq64, 1
  %s2 = shl.i64 %le64, 2
  %o1 = or.i64 %lt64, %s1
  %o2 = or.i64 %o1, %s2
  ret %o2
}

func @sdiv_safe_i64(%a: i64, %b: i64) -> i64 {
entry:
  %q = sdiv.safe.i64 %a, %b
  %r = srem.safe.i64 %a, %b
  %s = add.i64 %q, %r
  ret %s
}

func @urem_safe_i64(%a: i64, %b: i64) -> i64 {
entry:
  %r = urem.safe.i64 %a, %b
  ret %r
}

func @sdiv_i16(%a: i16, %b: i16) -> i16 {
entry:
  %q = sdiv.i16 %a, %b
  %r = srem.i16 %a, %b
  %s = add.i16 %q, %r
  ret %s
}

func @i1_slt(%a: i1, %b: i1) -> i64 {
entry:
  %c = icmp.slt.i1 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @i1_add(%a: i1, %b: i1) -> i1 {
entry:
  %s = add.i1 %a, %b
  %m = mul.i1 %s, %a
  ret %m
}

func @i1_sdiv_safe(%a: i1, %b: i1) -> i1 {
entry:
  %q = sdiv.safe.i1 %a, %b
  ret %q
}

func @icmp_mask_i64(%a: i64, %b: i64) -> i64 {
entry:
  %e = icmp.eq.i64 %a, %b
  %n = icmp.ne.i64 %a, %b
  %ul = icmp.ult.i64 %a, %b
  %ule = icmp.ule.i64 %a, %b
  %ug = icmp.ugt.i64 %a, %b
  %uge = icmp.uge.i64 %a, %b
  %sl = icmp.slt.i64 %a, %b
  %sle = icmp.sle.i64 %a, %b
  %sg = icmp.sgt.i64 %a, %b
  %sge = icmp.sge.i64 %a, %b
  %r0 = zext.i64 %e
  %r1 = zext.i64 %n
  %r2 = zext.i64 %ul
  %r3 = zext.i64 %ule
  %r4 = zext.i64 %ug
  %r5 = zext.i64 %uge
  %r6 = zext.i64 %sl
  %r7 = zext.i64 %sle
  %r8 = zext.i64 %sg
  %r9 = zext.i64 %sge
  %x1 = shl.i64 %r1, 1
  %x2 = shl.i64 %r2, 2
  %x3 = shl.i64 %r3, 3
  %x4 = shl.i64 %r4, 4
  %x5 = shl.i64 %r5, 5
  %x6 = shl.i64 %r6, 6
  %x7 = shl.i64 %r7, 7
  %x8 = shl.i64 %r8, 8
  %x9 = shl.i64 %r9, 9
  %o0 = or.i64 %r0, %x1
  %o1 = or.i64 %o0, %x2
  %o2 = or.i64 %o1, %x3
  %o3 = or.i64 %o2, %x4
  %o4 = or.i64 %o3, %x5
  %o5 = or.i64 %o4, %x6
  %o6 = or.i64 %o5, %x7
  %o7 = or.i64 %o6, %x8
  %o8 = or.i64 %o7, %x9
  ret %o8
}

func @const_neg() -> i64 {
entry:
  %a = const.i64 -5
  %b = const.i64 0x7FFF0000FFFF0000
  %c = xor.i64 %a, %b
  ret %c
}

func @swap_loop(%n: i64) -> i64 {
entry:
  %one = const.i64 1
  %two = const.i64 2
  br loop(%one, %two, %n)

loop(%a: i64, %b: i64, %k: i64):
  %c = icmp.sgt.i64 %k, %one
  %n2 = sub.i64 %k, %one
  brif %c, loop(%b, %a, %n2), exit(%a)

exit(%r: i64):
  ret %r
}

func @rec(%n: i64) -> i64 {
entry:
  %one = const.i64 1
  %c = icmp.sle.i64 %n, %one
  brif %c, base, step

base:
  ret %one

step:
  %nm = sub.i64 %n, %one
  %sub = call @rec(%nm)
  %mul = mul.i64 %n, %sub
  ret %mul
}

func @inc_global(%x: i64) -> i64 {
entry:
  %p = global.addr @g64
  %old = load.i64 %p, align 8
  %new = add.i64 %old, %x
  store.i64 %p, %new, align 8
  ret %new
}

func @get_global() -> i64 {
entry:
  %p = global.addr @g64
  %v = load.i64 %p, align 8
  ret %v
}

func @set_void(%x: i64) -> void {
entry:
  %p = global.addr @g64
  store.i64 %p, %x, align 8
  ret
}

func @globals32(%x: i32) -> i32 {
entry:
  %p = global.addr @g32
  %old = load.i32 %p, align 4
  %new = add.i32 %old, %x
  store.i32 %p, %new, align 4
  ret %new
}

func @alloca_sum() -> i64 {
entry:
  %buf = alloca.i64 4, align 8
  %p0 = ptradd %buf, 0
  %v0 = const.i64 0
  store.i64 %p0, %v0, align 8
  %p1 = ptradd %buf, 8
  %v1 = const.i64 11
  store.i64 %p1, %v1, align 8
  %p2 = ptradd %buf, 16
  %v2 = const.i64 22
  store.i64 %p2, %v2, align 8
  %p3 = ptradd %buf, 24
  %v3 = const.i64 33
  store.i64 %p3, %v3, align 8
  %a0 = load.i64 %p0, align 8
  %a1 = load.i64 %p1, align 8
  %a2 = load.i64 %p2, align 8
  %a3 = load.i64 %p3, align 8
  %s0 = add.i64 %a0, %a1
  %s1 = add.i64 %s0, %a2
  %s2 = add.i64 %s1, %a3
  ret %s2
}

func @fill_buf(%buf: ptr) -> i64 {
entry:
  %p0 = ptradd %buf, 0
  %b = const.i8 -85
  store.i8 %p0, %b, align 1
  %p2 = ptradd %buf, 2
  %h = const.i16 48879
  store.i16 %p2, %h, align 2
  %p4 = ptradd %buf, 4
  %w = const.i32 -1985229329
  store.i32 %p4, %w, align 4
  %p8 = ptradd %buf, 8
  %d = const.i64 81985529216486895
  store.i64 %p8, %d, align 8
  %l0 = load.i8 %p0, align 1
  %l2 = load.i16 %p2, align 2
  %l4 = load.i32 %p4, align 4
  %l8 = load.i64 %p8, align 8
  %e0 = zext.i64 %l0
  %e2 = zext.i64 %l2
  %e4 = zext.i64 %l4
  %s0 = xor.i64 %e0, %e2
  %s1 = xor.i64 %s0, %e4
  %s2 = xor.i64 %s1, %l8
  ret %s2
}

func @load_off(%p: ptr, %off: i64) -> i64 {
entry:
  %q = ptradd %p, %off
  %v = load.i64 %q, align 8
  ret %v
}

func @args8i(%a0: i64, %a1: i64, %a2: i64, %a3: i64, %a4: i64, %a5: i64, %a6: i64, %a7: i64) -> i64 {
entry:
  %s0 = add.i64 %a0, %a1
  %s1 = add.i64 %a2, %a3
  %s2 = add.i64 %a4, %a5
  %s3 = add.i64 %a6, %a7
  %t0 = add.i64 %s0, %s1
  %t1 = add.i64 %s2, %s3
  %r = add.i64 %t0, %t1
  ret %r
}

func @apply(%fn: ptr, %x: i64) -> i64 {
entry:
  %r = call.i64 %fn(%x)
  ret %r
}

func @large_frame(%x: i64) -> i64 {
entry:
  %buf = alloca.i8 40000, align 16
  %p = ptradd %buf, 39999
  %v = trunc.i8 %x
  store.i8 %p, %v, align 1
  %l = load.i8 %p, align 1
  %e = zext.i64 %l
  %plus = add.i64 %e, %x
  ret %plus
}

func @select_test(%c: i1, %a: i64, %b: i64) -> i64 {
entry:
  %r = select %c, %a, %b
  ret %r
}

func @freeze_i64(%x: i64) -> i64 {
entry:
  %f = freeze %x
  ret %f
}

func @check_ok(%p: ptr, %i: i64, %n: i64) -> i64 {
entry:
  check.null %p
  check.bounds %i, %n
  %q = ptradd %p, %i
  %v = load.i8 %q, align 1
  %e = zext.i64 %v
  ret %e
}
