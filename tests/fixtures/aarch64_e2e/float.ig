func @f64ops(%a: f64, %b: f64) -> f64 {
entry:
  %s = fadd.f64 %a, %b
  %d = fsub.f64 %s, %a
  %m = fmul.f64 %d, %b
  %q = fdiv.f64 %m, %b
  %n = fneg.f64 %q
  %r = fabs.f64 %n
  ret %r
}

func @f32ops(%a: f32, %b: f32) -> f32 {
entry:
  %s = fadd.f32 %a, %b
  %d = fsub.f32 %s, %a
  %m = fmul.f32 %d, %b
  %q = fdiv.f32 %m, %a
  %n = fneg.f32 %q
  %r = fabs.f32 %n
  ret %r
}

func @fcmp_oeq(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.oeq.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_one(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.one.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_ne(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.ne.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_olt(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.olt.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_ole(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.ole.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_ogt(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.ogt.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_oge(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.oge.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_ord(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.ord.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp_uno(%a: f64, %b: f64) -> i64 {
entry:
  %c = fcmp.uno.f64 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp32_olt(%a: f32, %b: f32) -> i64 {
entry:
  %c = fcmp.olt.f32 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp32_eq(%a: f32, %b: f32) -> i64 {
entry:
  %c = fcmp.eq.f32 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @fcmp32_one(%a: f32, %b: f32) -> i64 {
entry:
  %c = fcmp.one.f32 %a, %b
  %r = zext.i64 %c
  ret %r
}

func @conv_i64_f64(%x: i64) -> f64 {
entry:
  %f = sitofp.f64 %x
  ret %f
}

func @conv_u64_f64(%x: i64) -> f64 {
entry:
  %f = uitofp.f64 %x
  ret %f
}

func @conv_i32_f64(%x: i32) -> f64 {
entry:
  %f = sitofp.f64 %x
  ret %f
}

func @conv_i8_f64(%x: i8) -> f64 {
entry:
  %f = sitofp.f64 %x
  ret %f
}

func @conv_f64_i64(%x: f64) -> i64 {
entry:
  %v = fptosi.i64 %x
  ret %v
}

func @conv_f64_u64(%x: f64) -> i64 {
entry:
  %v = fptoui.i64 %x
  ret %v
}

func @conv_f64_i32(%x: f64) -> i32 {
entry:
  %v = fptosi.i32 %x
  ret %v
}

func @conv_f64_i16(%x: f64) -> i16 {
entry:
  %v = fptosi.i16 %x
  ret %v
}

func @conv_f64_f32(%x: f64) -> f32 {
entry:
  %v = fptrunc.f32 %x
  ret %v
}

func @conv_f32_f64(%x: f32) -> f64 {
entry:
  %v = fpext.f64 %x
  ret %v
}

func @conv_bitcast_f2i(%x: f64) -> i64 {
entry:
  %v = bitcast.i64 %x
  ret %v
}

func @conv_bitcast_i2f(%x: i64) -> f64 {
entry:
  %v = bitcast.f64 %x
  ret %v
}

func @conv_bitcast_f32(%x: f32) -> i32 {
entry:
  %v = bitcast.i32 %x
  ret %v
}

func @conv_bitcast_i2f32(%x: i32) -> f32 {
entry:
  %v = bitcast.f32 %x
  ret %v
}

func @select_f64(%c: i1, %a: f64, %b: f64) -> f64 {
entry:
  %r = select %c, %a, %b
  ret %r
}

func @args8f(%a0: f64, %a1: f64, %a2: f64, %a3: f64, %a4: f64, %a5: f64, %a6: f64, %a7: f64) -> f64 {
entry:
  %s0 = fadd.f64 %a0, %a1
  %s1 = fadd.f64 %a2, %a3
  %s2 = fadd.f64 %a4, %a5
  %s3 = fadd.f64 %a6, %a7
  %t0 = fadd.f64 %s0, %s1
  %t1 = fadd.f64 %s2, %s3
  %r = fadd.f64 %t0, %t1
  ret %r
}

func @mixed(%a0: i64, %f0: f64, %a1: i64, %f1: f64, %a2: i64, %f2: f64, %a3: i64, %f3: f64, %a4: i64, %f4: f64, %a5: i64, %f5: f64, %a6: i64, %f6: f64, %a7: i64, %f7: f64) -> f64 {
entry:
  %s0 = add.i64 %a0, %a1
  %s1 = add.i64 %a2, %a3
  %s2 = add.i64 %a4, %a5
  %s3 = add.i64 %a6, %a7
  %t0 = add.i64 %s0, %s1
  %t1 = add.i64 %s2, %s3
  %ti = add.i64 %t0, %t1
  %fi = sitofp.f64 %ti
  %fsum0 = fadd.f64 %f0, %f1
  %fsum1 = fadd.f64 %f2, %f3
  %fsum2 = fadd.f64 %f4, %f5
  %fsum3 = fadd.f64 %f6, %f7
  %ft0 = fadd.f64 %fsum0, %fsum1
  %ft1 = fadd.f64 %fsum2, %fsum3
  %fsum = fadd.f64 %ft0, %ft1
  %r = fadd.f64 %fi, %fsum
  ret %r
}

func @float_mem(%p: ptr, %a: f64, %b: f32) -> f64 {
entry:
  store.f64 %p, %a, align 8
  %q = ptradd %p, 8
  store.f32 %q, %b, align 4
  %r = ptradd %p, 8
  %lf = load.f32 %r, align 4
  %ld = load.f64 %p, align 8
  %out = fpext.f64 %lf
  %sum = fadd.f64 %ld, %out
  ret %sum
}

func @many_args(%i0: i64, %f0: f64, %i1: i64, %f1: f64, %i2: i64, %f2: f64, %i3: i64, %f3: f64, %i4: i64, %f4: f64, %i5: i64, %f5: f64, %i6: i64, %f6: f64, %i7: i64, %f7: f64, %i8: i64, %f8: f64, %i9: i64, %f9: f64) -> f64 {
entry:
  %wi0 = sitofp.f64 %i0
  %wi1 = sitofp.f64 %i1
  %wi2 = sitofp.f64 %i2
  %wi3 = sitofp.f64 %i3
  %wi4 = sitofp.f64 %i4
  %wi5 = sitofp.f64 %i5
  %wi6 = sitofp.f64 %i6
  %wi7 = sitofp.f64 %i7
  %wi8 = sitofp.f64 %i8
  %wi9 = sitofp.f64 %i9
  %ten = const.f64 10.0
  %a0 = fadd.f64 %wi0, %f0
  %m1 = fmul.f64 %a0, %ten
  %b1 = fadd.f64 %m1, %wi1
  %a1 = fsub.f64 %b1, %f1
  %m2 = fmul.f64 %a1, %ten
  %b2 = fadd.f64 %m2, %wi2
  %a2 = fsub.f64 %b2, %f2
  %m3 = fmul.f64 %a2, %ten
  %b3 = fadd.f64 %m3, %wi3
  %a3 = fsub.f64 %b3, %f3
  %m4 = fmul.f64 %a3, %ten
  %b4 = fadd.f64 %m4, %wi4
  %a4 = fsub.f64 %b4, %f4
  %m5 = fmul.f64 %a4, %ten
  %b5 = fadd.f64 %m5, %wi5
  %a5 = fsub.f64 %b5, %f5
  %m6 = fmul.f64 %a5, %ten
  %b6 = fadd.f64 %m6, %wi6
  %a6 = fsub.f64 %b6, %f6
  %m7 = fmul.f64 %a6, %ten
  %b7 = fadd.f64 %m7, %wi7
  %a7 = fsub.f64 %b7, %f7
  %m8 = fmul.f64 %a7, %ten
  %b8 = fadd.f64 %m8, %wi8
  %a8 = fsub.f64 %b8, %f8
  %m9 = fmul.f64 %a8, %ten
  %b9 = fadd.f64 %m9, %wi9
  %a9 = fsub.f64 %b9, %f9
  ret %a9
}

func @make_quad(%x: f64) -> (f64, f64, f64, f64) {
entry:
  %two = const.f64 2.0
  %b = fmul.f64 %x, %two
  %c = fmul.f64 %b, %two
  %d = fmul.f64 %c, %two
  ret %x, %b, %c, %d
}

struct @triple size 12 align 4 { f32 0, f32 4, f32 8 }
struct @wide size 24 align 8 { i64 0, i64 8, i64 16 }
struct @pair size 16 align 8 { i64 0, i64 8 }

func @keep_triple(%s: ptr byval @triple) -> ptr byval @triple {
entry:
  ret %s
}

func @keep_wide(%x: i64, %s: ptr byval @wide) -> ptr byval @wide {
entry:
  ret %s
}

func @late_pair(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %s: ptr byval @pair, %t: i64) -> ptr byval @pair {
entry:
  ret %s
}

func @through_structs(%s: ptr byval @wide, %p: ptr byval @pair) -> ptr byval @wide {
entry:
  %z = const.i64 0
  %q = call.ptr byval @pair @late_pair(%z, %z, %z, %z, %z, %z, %z, %p byval @pair, %z)
  %r = call.ptr byval @wide @keep_wide(%z, %s byval @wide)
  ret %r
}

func @call_variadic(%a: f64, %b: i64, %c: f64) -> f64 {
entry:
  %n = const.i32 3
  %r = call.f64 @sum_variadic(%n, ..., %a, %b, %c)
  ret %r
}

func @add_variadic(%n: i64, ...) -> i64 {
entry:
  %ap = alloca.i64 32, align 16
  %zero = const.i64 0
  va_start %ap
  br loop(%zero, %zero)
loop(%i: i64, %acc: i64):
  %more = icmp.slt.i64 %i, %n
  brif %more, body, done
body:
  %x = va_arg.i64 %ap
  %d = va_arg.f64 %ap
  %di = fptosi.i64 %d
  %ten = const.i64 10
  %one = const.i64 1
  %m = mul.i64 %acc, %ten
  %b = add.i64 %m, %x
  %c = add.i64 %b, %di
  %j = add.i64 %i, %one
  br loop(%j, %c)
done:
  ret %acc
}

func @far_slot(%x: i64) -> i64 {
entry:
  %big = alloca.i64 1024, align 8
  %far = alloca.i64 1, align 8
  store.i64 %big, %x, align 8
  store.i64 %far, %x, align 8
  %a = load.i64 %big, align 8
  %b = load.i64 %far, align 8
  %r = add.i64 %a, %b
  ret %r
}

thread_local global @per_thread: i64 = 5, align 8
thread_local extern @outside_thread: i64

func @bump_per_thread() -> i64 {
entry:
  %p = global.addr @per_thread
  %q = global.addr @outside_thread
  %a = load.i64 %p, align 8
  %one = const.i64 1
  %b = add.i64 %a, %one
  store.i64 %p, %b, align 8
  %c = load.i64 %q, align 8
  %r = add.i64 %b, %c
  ret %r
}

func @sum_triples(%n: i64, ...) -> f32 {
entry:
  %ap = alloca.i64 32, align 16
  va_start %ap
  %a = va_arg.ptr byval @triple %ap
  %b = va_arg.ptr byval @triple %ap
  %c = va_arg.ptr byval @wide %ap
  %x = load.f32 %a, align 4
  %y = load.f32 %b, align 4
  %z = load.i64 %c, align 8
  %zf = sitofp.f32 %z
  %s = fadd.f32 %x, %y
  %r = fadd.f32 %s, %zf
  ret %r
}
