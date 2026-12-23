func @wide_ret(%x: i64) -> i256 {
entry:
  %a = sext.i256 %x
  %big = const.i256 123456789012345678901234567890
  %r = add.i256 %a, %big
  ret %r
}
func @wide_call(%x: i64) -> i64 {
entry:
  %v = call.i256 @wide_ret(%x)
  %lo = trunc.i64 %v
  %sh = const.i256 64
  %hi = lshr.i256 %v, %sh
  %hi64 = trunc.i64 %hi
  %res = xor.i64 %lo, %hi64
  ret %res
}
func @checked_trap(%x: i64) -> i64 {
entry:
  %a = sext.i128 %x
  %one = const.i128 1
  %r = add.trap.s.i128 %a, %one, trap 42
  %f = sitofp.f64 %r
  %back = fptosi.i128 %f
  %out = trunc.i64 %back
  ret %out
}
func @triple(%x: i64) -> (i64, i64, i128) {
entry:
  %one = const.i64 1
  %two = const.i64 2
  %a = add.i64 %x, %one
  %b = add.i64 %x, %two
  %w = sext.i128 %x
  ret %a, %b, %w
}
func @triple_call(%x: i64) -> i64 {
entry:
  %a, %b, %w = call @triple(%x)
  %lo = trunc.i64 %w
  %ab = add.i64 %a, %b
  %res = add.i64 %ab, %lo
  ret %res
}
