func @fact(%n: i64) -> i64 {
entry:
  %one = const.i64 1
  %base = icmp.sle.i64 %n, %one
  brif %base, done(%one), step(%n)
step(%x: i64):
  %m = sub.i64 %x, %one
  %r = call.i64 @fact(%m)
  %v = mul.i64 %x, %r
  ret %v
done(%v2: i64):
  ret %v2
}
