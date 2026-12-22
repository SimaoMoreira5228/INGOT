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
