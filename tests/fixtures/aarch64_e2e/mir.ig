global @gm8: i8 = -3
global @gm16: i16 = 1000
global @gm32: i32 = -70000
global @gm64: i64 = 4886718345
global @gmf32: f32 = 1.5
global @gmf64: f64 = -2.25

func @bump(%x: i64) -> i64 {
entry:
  %one = const.i64 1
  %r = add.i64 %x, %one
  ret %r
}

func @pressure_gpr(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
entry:
  %c3 = const.i64 3
  %c5 = const.i64 5
  %c7 = const.i64 7
  %c11 = const.i64 11
  %c13 = const.i64 13
  %c17 = const.i64 17
  %t0 = mul.i64 %a, %c3
  %t1 = mul.i64 %b, %c5
  %t2 = mul.i64 %c, %c7
  %t3 = mul.i64 %d, %c11
  %t4 = mul.i64 %e, %c13
  %t5 = mul.i64 %f, %c17
  %t6 = xor.i64 %t0, %t1
  %t7 = sub.i64 %t2, %t3
  %t8 = add.i64 %t4, %t5
  %t9 = add.i64 %t6, %t7
  %t10 = add.i64 %t9, %t8
  %r = call.i64 @bump(%t10)
  %u0 = add.i64 %r, %t0
  %u1 = add.i64 %u0, %t1
  %u2 = add.i64 %u1, %t2
  %u3 = add.i64 %u2, %t3
  %u4 = add.i64 %u3, %t4
  %u5 = add.i64 %u4, %t5
  %u6 = add.i64 %u5, %t6
  %u7 = add.i64 %u6, %t7
  %u8 = add.i64 %u7, %t8
  %v0 = add.i64 %u8, %a
  %v1 = add.i64 %v0, %b
  %v2 = add.i64 %v1, %c
  %v3 = add.i64 %v2, %d
  %v4 = add.i64 %v3, %e
  %v5 = add.i64 %v4, %f
  ret %v5
}

func @fbump(%x: f64) -> f64 {
entry:
  %one = const.f64 1.0
  %r = fadd.f64 %x, %one
  ret %r
}

func @pressure_fpr(%a: f64, %b: f64, %c: f64, %d: f64, %e: f64, %f: f64, %g: f64, %h: f64) -> f64 {
entry:
  %m2 = const.f64 2.0
  %m3 = const.f64 0.5
  %s0 = fmul.f64 %a, %b
  %s1 = fmul.f64 %c, %d
  %s2 = fmul.f64 %e, %f
  %s3 = fmul.f64 %g, %h
  %t0 = fsub.f64 %s0, %s1
  %t1 = fadd.f64 %s2, %s3
  %t2 = fmul.f64 %t0, %m2
  %t3 = fmul.f64 %t1, %m3
  %t4 = fadd.f64 %t2, %t3
  %r = call.f64 @fbump(%t4)
  %u0 = fadd.f64 %r, %s0
  %u1 = fadd.f64 %u0, %s1
  %u2 = fadd.f64 %u1, %s2
  %u3 = fadd.f64 %u2, %s3
  %u4 = fadd.f64 %u3, %t0
  %u5 = fadd.f64 %u4, %t1
  %u6 = fadd.f64 %u5, %t2
  %u7 = fadd.f64 %u6, %t3
  %v0 = fadd.f64 %u7, %a
  %v1 = fadd.f64 %v0, %b
  %v2 = fadd.f64 %v1, %c
  %v3 = fadd.f64 %v2, %d
  %v4 = fadd.f64 %v3, %e
  %v5 = fadd.f64 %v4, %f
  %v6 = fadd.f64 %v5, %g
  %v7 = fadd.f64 %v6, %h
  ret %v7
}

func @mem_scaled(%p: ptr, %i: i64, %v: i64) -> i64 {
entry:
  %off = shl.i64 %i, 3
  %q = ptradd %p, %off
  store.i64 %q, %v, align 8
  %l = load.i64 %q, align 8
  ret %l
}

func @alloca_scaled(%i: i64, %v: i64) -> i64 {
entry:
  %buf = alloca.i64 64, align 16
  %off = shl.i64 %i, 3
  %q = ptradd %buf, %off
  store.i64 %q, %v, align 8
  %p = ptradd %buf, 504
  store.i64 %p, %v, align 8
  %r = load.i64 %p, align 8
  ret %r
}

func @globals_add(%y: f64) -> i64 {
entry:
  %p8 = global.addr @gm8
  %l8 = load.i8 %p8, align 1
  %e8 = sext.i64 %l8
  %p16 = global.addr @gm16
  %l16 = load.i16 %p16, align 2
  %e16 = zext.i64 %l16
  %p32 = global.addr @gm32
  %l32 = load.i32 %p32, align 4
  %e32 = sext.i64 %l32
  %p64 = global.addr @gm64
  %l64 = load.i64 %p64, align 8
  %s0 = add.i64 %e8, %e16
  %s1 = add.i64 %s0, %e32
  %s2 = add.i64 %s1, %l64
  %pf32 = global.addr @gmf32
  %lf32 = load.f32 %pf32, align 4
  %ff32 = fpext.f64 %lf32
  %pf64 = global.addr @gmf64
  %lf64 = load.f64 %pf64, align 8
  %fs0 = fadd.f64 %lf64, %y
  %fs1 = fadd.f64 %fs0, %ff32
  %fi = fptosi.i64 %fs1
  %r = add.i64 %s2, %fi
  ret %r
}

func @globals_store(%v: i32) -> i32 {
entry:
  %p32 = global.addr @gm32
  store.i32 %p32, %v, align 4
  %pf64 = global.addr @gmf64
  %vf = const.f64 4.5
  store.f64 %pf64, %vf, align 8
  %old = load.i32 %p32, align 4
  ret %old
}

func @rotate4(%n: i64) -> i64 {
entry:
  %a = const.i64 1
  %b = const.i64 2
  %c = const.i64 3
  %d = const.i64 4
  br loop(%a, %b, %c, %d, %n)

loop(%p0: i64, %p1: i64, %p2: i64, %p3: i64, %k: i64):
  %zero = const.i64 0
  %cond = icmp.sgt.i64 %k, %zero
  %one = const.i64 1
  %nk = sub.i64 %k, %one
  brif %cond, loop(%p1, %p2, %p3, %p0, %nk), exit(%p0)

exit(%r: i64):
  ret %r
}

func @mix_fn(%a: i64, %b: f64) -> f64 {
entry:
  %af = sitofp.f64 %a
  %prod = fmul.f64 %af, %b
  %quarter = const.f64 0.25
  %r = fadd.f64 %prod, %quarter
  ret %r
}

func @apply_mix(%fn: ptr, %a: i64, %b: f64) -> f64 {
entry:
  %r = call.f64 %fn(%a, %b)
  ret %r
}

func @narrow_mix(%a: i32, %b: i32, %c: i1) -> i64 {
entry:
  %ta = trunc.i8 %a
  %tb8 = trunc.i8 %b
  %tb16 = trunc.i16 %b
  %se = sext.i64 %ta
  %ze = zext.i64 %tb16
  %cond = icmp.slt.i8 %ta, %tb8
  %sel = select %c, %se, %ze
  %cond64 = zext.i64 %cond
  %sum = add.i64 %sel, %cond64
  ret %sum
}

func @shrink_fast(%x: i64) -> i64 {
entry:
  %zero = const.i64 0
  %cond = icmp.eq.i64 %x, %zero
  brif %cond, fast, slow
fast:
  %answer = const.i64 42
  ret %answer
slow:
  %buf = alloca.i64 4, align 8
  %p = ptradd %buf, 8
  store.i64 %p, %x, align 8
  %v = load.i64 %p, align 8
  %r = call.i64 @bump(%v)
  ret %r
}
