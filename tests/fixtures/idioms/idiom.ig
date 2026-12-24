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

func @popcount64(%x: i64) -> i64 {
entry:
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%x, %zero)
loop(%v: i64, %acc: i64):
  %cond = icmp.ne.i64 %v, %zero
  brif %cond, body, exit(%acc)
body:
  %bit = and.i64 %v, %one
  %next_acc = add.i64 %acc, %bit
  %next_v = lshr.i64 %v, %one
  br latch
latch:
  br loop(%next_v, %next_acc)
exit(%res: i64):
  ret %res
}

func @popcount32(%x: i32) -> i32 {
entry:
  %zero = const.i32 0
  %one = const.i32 1
  br loop(%x, %zero)
loop(%v: i32, %acc: i32):
  %cond = icmp.ne.i32 %v, %zero
  brif %cond, body, exit(%acc)
body:
  %bit = and.i32 %v, %one
  %next_acc = add.i32 %acc, %bit
  %next_v = lshr.i32 %v, %one
  br latch
latch:
  br loop(%next_v, %next_acc)
exit(%res: i32):
  ret %res
}

func @bswap32(%x: i32) -> i32 {
entry:
  %m0 = const.i32 255
  %m1 = const.i32 65280
  %s8 = const.i32 8
  %s24 = const.i32 24
  %a = and.i32 %x, %m0
  %a2 = shl.i32 %a, %s24
  %b = and.i32 %x, %m1
  %b2 = shl.i32 %b, %s8
  %c = lshr.i32 %x, %s8
  %c2 = and.i32 %c, %m1
  %d = lshr.i32 %x, %s24
  %o1 = or.i32 %a2, %b2
  %o2 = or.i32 %o1, %c2
  %o3 = or.i32 %o2, %d
  ret %o3
}

func @bswap64(%x: i64) -> i64 {
entry:
  %m0 = const.i64 255
  %m1 = const.i64 65280
  %m2 = const.i64 16711680
  %m3 = const.i64 4278190080
  %s8 = const.i64 8
  %s24 = const.i64 24
  %s40 = const.i64 40
  %s56 = const.i64 56
  %a = and.i64 %x, %m0
  %a2 = shl.i64 %a, %s56
  %b = and.i64 %x, %m1
  %b2 = shl.i64 %b, %s40
  %c = and.i64 %x, %m2
  %c2 = shl.i64 %c, %s24
  %d = and.i64 %x, %m3
  %d2 = shl.i64 %d, %s8
  %e = lshr.i64 %x, %s8
  %e2 = and.i64 %e, %m3
  %f = lshr.i64 %x, %s24
  %f2 = and.i64 %f, %m2
  %g = lshr.i64 %x, %s40
  %g2 = and.i64 %g, %m1
  %h = lshr.i64 %x, %s56
  %o1 = or.i64 %a2, %b2
  %o2 = or.i64 %o1, %c2
  %o3 = or.i64 %o2, %d2
  %o4 = or.i64 %o3, %e2
  %o5 = or.i64 %o4, %f2
  %o6 = or.i64 %o5, %g2
  %o7 = or.i64 %o6, %h
  ret %o7
}

func @crc_byte(%state: i32, %byte: i32) -> i32 {
entry:
  %zero = const.i32 0
  %one = const.i32 1
  %eight = const.i32 8
  %poly = const.i32 -306674912
  %start = xor.i32 %state, %byte
  br loop(%zero, %start)
loop(%k: i32, %s: i32):
  %cond = icmp.ult.i32 %k, %eight
  brif %cond, body, exit(%s)
body:
  %masked = and.i32 %s, %one
  %is_set = icmp.ne.i32 %masked, %zero
  %shifted = lshr.i32 %s, %one
  %xored = xor.i32 %shifted, %poly
  %next = select %is_set, %xored, %shifted
  br latch
latch:
  %nextk = add.i32 %k, %one
  br loop(%nextk, %next)
exit(%r: i32):
  ret %r
}

func @popcount8(%x: i8) -> i8 {
entry:
  %zero = const.i8 0
  %one = const.i8 1
  br loop(%x, %zero)
loop(%v: i8, %acc: i8):
  %cond = icmp.ne.i8 %v, %zero
  brif %cond, body, exit(%acc)
body:
  %bit = and.i8 %v, %one
  %next_acc = add.i8 %acc, %bit
  %next_v = lshr.i8 %v, %one
  br latch
latch:
  br loop(%next_v, %next_acc)
exit(%res: i8):
  ret %res
}

func @popcount16(%x: i16) -> i16 {
entry:
  %zero = const.i16 0
  %one = const.i16 1
  br loop(%x, %zero)
loop(%v: i16, %acc: i16):
  %cond = icmp.ne.i16 %v, %zero
  brif %cond, body, exit(%acc)
body:
  %bit = and.i16 %v, %one
  %next_acc = add.i16 %acc, %bit
  %next_v = lshr.i16 %v, %one
  br latch
latch:
  br loop(%next_v, %next_acc)
exit(%res: i16):
  ret %res
}

func @bswap16(%x: i16) -> i16 {
entry:
  %m0 = const.i16 255
  %s8 = const.i16 8
  %a = and.i16 %x, %m0
  %a2 = shl.i16 %a, %s8
  %b = lshr.i16 %x, %s8
  %b2 = and.i16 %b, %m0
  %res = or.i16 %a2, %b2
  ret %res
}
