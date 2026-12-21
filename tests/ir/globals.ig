global @counter: i64 = 7
func @inc(%x: i64) -> i64 {
entry:
  %p = global.addr @counter
  %old = load.i64 %p, align 8
  %new = add.i64 %old, %x
  store.i64 %p, %new, align 8
  ret %new
}
