global @in: v8xi32 = { 3, 5, 7, 11, 13, 17, 19, 23 }
global @out: v8xi32 = { 0, 0, 0, 0, 0, 0, 0, 0 }

func @add1(%x: i64) -> i64 {
entry:
  %a = add.i64 %x, 1
  ret %a
}

func @caller(%x: i64) -> i64 {
entry:
  %r = call.i64 @add1(%x)
  %s = add.i64 %r, 2
  ret %s
}

func @tailcaller(%x: i64) -> i64 {
entry:
  %r = call.i64 tail @add1(%x)
  ret %r
}

func @secret_helper(%x: i32) -> i32 {
entry:
  %a = secret add.i32 %x, 1
  ret %a
}

func @vecadd(%n: i64, %k: i32) -> void {
entry:
  %in = global.addr @in
  %out = global.addr @out
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%zero)
loop(%i: i64):
  %cond = icmp.slt.i64 %i, %n
  brif %cond, body, exit
body:
  %off = shl.i64 %i, 2
  %pin = ptradd %in, %off
  %v = load.i32 %pin, align 4
  %res = add.i32 %v, %k
  %pout = ptradd %out, %off
  store.i32 %pout, %res, align 4
  br latch
latch:
  %next = add.i64 %i, %one
  br loop(%next)
exit:
  ret
}

func @badloop(%n: i64, %k: i32) -> void {
entry:
  %in = global.addr @in
  %out = global.addr @out
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%zero)
loop(%i: i64):
  %cond = icmp.slt.i64 %i, %n
  brif %cond, body, exit
body:
  %off = shl.i64 %i, 2
  %pin = ptradd %in, %off
  %v = load.i32 %pin, align 4
  %r = call.i32 @secret_helper(%v)
  %pout = ptradd %out, %off
  store.i32 %pout, %r, align 4
  br latch
latch:
  %next = add.i64 %i, %one
  br loop(%next)
exit:
  ret
}
