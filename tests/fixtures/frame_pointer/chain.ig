func @fp_leaf(%x: i64) -> i64 {
entry:
  %r = add.i64 %x, %x
  ret %r
}

func @fp_inner(%x: i64) -> i64 {
entry:
  %r = call.i64 @to_probe(%x)
  %one = const.i64 1
  %s = add.i64 %r, %one
  ret %s
}

func @fp_shrink(%x: i64) -> i64 {
entry:
  %zero = const.i64 0
  %c = icmp.eq.i64 %x, %zero
  brif %c, fast, slow
fast:
  ret %x
slow:
  %r = call.i64 @to_inner(%x)
  %s = add.i64 %r, %x
  ret %s
}

func @fp_dynamic(%x: i64) -> i64 {
entry:
  %buf = alloca.i64 %x, align 8
  store.i64 %buf, %x
  %r = call.i64 @to_shrink(%x)
  %v = load.i64 %buf
  %s = add.i64 %r, %v
  ret %s
}

func @fp_big(%x: i64) -> i64 {
entry:
  %buf = alloca.i64 1024, align 8
  store.i64 %buf, %x
  %r = call.i64 @to_dynamic(%x)
  %v = load.i64 %buf
  %s = add.i64 %r, %v
  ret %s
}

func @fp_tail(%x: i64) -> i64 {
entry:
  %r = call.i64 tail @to_big(%x)
  ret %r
}

func callconv @wide @fp_wide(%a: i64, %b: i64) -> i64 {
entry:
  %r = call.i64 @to_tail(%a)
  %s = add.i64 %r, %b
  ret %s
}

func callconv @loose @fp_loose(%a: i64, %b: i64) -> i64 {
entry:
  %s = add.i64 %a, %b
  ret %s
}

func @fp_many(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64, %g: i64, %h: i64, %i: i64, %j: i64) -> i64 {
entry:
  %s0 = add.i64 %a, %b
  %s1 = add.i64 %s0, %c
  %s2 = add.i64 %s1, %d
  %s3 = add.i64 %s2, %e
  %s4 = add.i64 %s3, %f
  %s5 = add.i64 %s4, %g
  %s6 = add.i64 %s5, %h
  %s7 = add.i64 %s6, %i
  %s8 = add.i64 %s7, %j
  %r = call.i64 @to_custom(%s8)
  ret %r
}

func @fp_custom(%x: i64) -> i64 {
entry:
  %r = call.i64 callconv @wide @fp_wide(%x, %x)
  ret %r
}

func @fp_pressure(%x: i64) -> i64 {
entry:
  %k = const.i64 3
  %a = mul.i64 %x, %k
  %b = mul.i64 %a, %k
  %c = mul.i64 %b, %k
  %d = mul.i64 %c, %k
  %e = mul.i64 %d, %k
  %f = mul.i64 %e, %k
  %g = mul.i64 %f, %k
  %h = mul.i64 %g, %k
  %i = mul.i64 %h, %k
  %j = mul.i64 %i, %k
  %l = mul.i64 %j, %k
  %m = mul.i64 %l, %k
  %n = mul.i64 %m, %k
  %o = mul.i64 %n, %k
  %r = call.i64 @to_probe(%x)
  %s0 = add.i64 %r, %a
  %s1 = add.i64 %s0, %b
  %s2 = add.i64 %s1, %c
  %s3 = add.i64 %s2, %d
  %s4 = add.i64 %s3, %e
  %s5 = add.i64 %s4, %f
  %s6 = add.i64 %s5, %g
  %s7 = add.i64 %s6, %h
  %s8 = add.i64 %s7, %i
  %s9 = add.i64 %s8, %j
  %s10 = add.i64 %s9, %l
  %s11 = add.i64 %s10, %m
  %s12 = add.i64 %s11, %n
  %s13 = add.i64 %s12, %o
  ret %s13
}
