func @loop_uninit(%x: i64) -> i64 {
entry:
  br loop(%x)
loop(%n: i64):
  %buf = alloca.i8 13, align 8
  %zero = const.i64 0
  %cond = icmp.eq.i64 %n, %zero
  brif %cond, read(%buf), write(%buf, %n)
write(%wptr: ptr, %wval: i64):
  store.i64 %wptr, %wval, align 8
  %wt = ptradd %wptr, 12
  %wb = trunc.i8 %wval
  store.i8 %wt, %wb, align 1
  br loop(%zero)
read(%rptr: ptr):
  %q = load.i64 %rptr, align 8
  %rt = ptradd %rptr, 12
  %b = load.i8 %rt, align 1
  %be = zext.i64 %b
  %sum = add.i64 %q, %be
  ret %sum
}

func @keep_result(%a: i64, %b: i64, %c: i64, %d: i64, %e: i64, %f: i64) -> i64 {
entry:
  %ab = add.i64 %a, %b
  %cd = add.i64 %c, %d
  %ef = add.i64 %e, %f
  %abcd = add.i64 %ab, %cd
  %sum = add.i64 %abcd, %ef
  %seven = const.i64 7
  %result = add.i64 %sum, %seven
  ret %result
}

func @keep_float(%x: f64) -> f64 {
entry:
  %y = fadd.f64 %x, %x
  ret %y
}
