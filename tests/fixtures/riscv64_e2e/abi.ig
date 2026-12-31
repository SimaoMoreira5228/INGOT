struct @ptr_double size 16 align 8 { ptr 0, f64 8 }

func @extend_registers(%x: i32) -> i64 {
entry:
  %m = const.i32 -428304605
  %h = xor.i32 %x, %m
  %r = call.i64 @wide_eight(%m, %h, %x, %m, %h, %x, %m, %h)
  ret %r
}

func @extend_stack(%x: i32) -> i64 {
entry:
  %m = const.i32 -428304605
  %h = xor.i32 %x, %m
  %r = call.i64 @wide_stack(%x, %x, %x, %x, %x, %x, %x, %x, %m, %h)
  ret %r
}

func @extend_indirect(%fn: ptr, %x: i32) -> i64 {
entry:
  %m = const.i32 -428304605
  %h = xor.i32 %x, %m
  %r = call.i64 %fn(%m, %h, %x, %m, %h, %x, %m, %h)
  ret %r
}

func @extend_tail(%x: i32) -> i64 {
entry:
  %m = const.i32 -428304605
  %h = xor.i32 %x, %m
  %r = call.i64 tail @wide_eight(%m, %h, %x, %m, %h, %x, %m, %h)
  ret %r
}

func @take_ptr_double(%s: ptr byval @ptr_double) -> f64 {
entry:
  %p = load.ptr %s, align 8
  %offset = const.i64 8
  %at = ptradd %s, %offset
  %d = load.f64 %at, align 8
  %v = load.i64 %p, align 8
  %f = sitofp.f64 %v
  %r = fadd.f64 %f, %d
  ret %r
}

func @pass_ptr_double(%s: ptr byval @ptr_double) -> f64 {
entry:
  %r = call.f64 @c_ptr_double(%s byval @ptr_double)
  ret %r
}
