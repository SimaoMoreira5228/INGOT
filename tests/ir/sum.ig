func @sum(%n: i64) -> i64 {
entry:
  %z = const.i64 0
  %c = icmp.sgt.i64 %n, %z
  brif %c, head(%n, %z), done(%z)
head(%i: i64, %acc: i64):
  %acc2 = add.i64 %acc, %i
  %one = const.i64 1
  %i2 = sub.i64 %i, %one
  %more = icmp.sgt.i64 %i2, %z
  brif %more, head(%i2, %acc2), done(%acc2)
done(%r: i64):
  ret %r
}
