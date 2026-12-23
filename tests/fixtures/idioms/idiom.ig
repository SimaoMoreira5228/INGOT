func @fill_bytes(%n: i64) -> i32 {
entry:
  %buf = alloca.i8 16, align 16
  %zero64 = const.i64 0
  store.i64 %buf, %zero64, align 8
  %byte = const.i8 65
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%zero)
loop(%i: i64):
  %cond = icmp.ult.i64 %i, %n
  brif %cond, body, exit
body:
  %addr = ptradd %buf, %i
  store.i8 %addr, %byte, align 1
  br latch
latch:
  %next = add.i64 %i, %one
  br loop(%next)
exit:
  %res = load.i32 %buf, align 4
  ret %res
}

func @copy_bytes(%n: i64) -> i64 {
entry:
  %src = alloca.i64 1, align 8
  %dst = alloca.i64 1, align 8
  %init = const.i64 72623859790382856
  %zero64 = const.i64 0
  store.i64 %src, %init, align 8
  store.i64 %dst, %zero64, align 8
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%zero)
loop(%i: i64):
  %cond = icmp.ult.i64 %i, %n
  brif %cond, body, exit
body:
  %p = ptradd %src, %i
  %v = load.i8 %p, align 1
  %q = ptradd %dst, %i
  store.i8 %q, %v, align 1
  br latch
latch:
  %next = add.i64 %i, %one
  br loop(%next)
exit:
  %res = load.i64 %dst, align 8
  ret %res
}
