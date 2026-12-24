func @tail_sum(%n: i64, %acc: i64) -> i64 {
entry:
  %zero = const.i64 0
  %done = icmp.sle.i64 %n, %zero
  brif %done, base, step

base:
  ret %acc

step:
  %one = const.i64 1
  %n1 = sub.i64 %n, %one
  %acc1 = add.i64 %acc, %n
  %r = call.i64 tail @tail_sum(%n1, %acc1)
  ret %r
}

func @call_tail_sum(%n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %r = call.i64 @tail_sum(%n, %zero)
  ret %r
}

func @is_even(%n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %done = icmp.eq.i64 %n, %zero
  brif %done, base, step

base:
  %one = const.i64 1
  ret %one

step:
  %one_s = const.i64 1
  %n1 = sub.i64 %n, %one_s
  %r = call.i64 tail @is_odd(%n1)
  ret %r
}

func @is_odd(%n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %done = icmp.eq.i64 %n, %zero
  brif %done, base, step

base:
  ret %zero

step:
  %one = const.i64 1
  %n1 = sub.i64 %n, %one
  %r = call.i64 tail @is_even(%n1)
  ret %r
}

func @call_is_even(%n: i64) -> i64 {
entry:
  %r = call.i64 @is_even(%n)
  ret %r
}

func @call_is_odd(%n: i64) -> i64 {
entry:
  %r = call.i64 @is_odd(%n)
  ret %r
}

func @tail8_target(%a0: i64, %a1: i64, %a2: i64, %a3: i64, %a4: i64, %a5: i64, %a6: i64, %a7: i64) -> i64 {
entry:
  %s0 = add.i64 %a0, %a1
  %s1 = add.i64 %a2, %a3
  %s2 = add.i64 %a4, %a5
  %s3 = add.i64 %a6, %a7
  %t0 = add.i64 %s0, %s1
  %t1 = add.i64 %s2, %s3
  %r = add.i64 %t0, %t1
  ret %r
}

func @tail8_caller(%a0: i64, %a1: i64, %a2: i64, %a3: i64, %a4: i64, %a5: i64, %a6: i64, %a7: i64) -> i64 {
entry:
  %r = call.i64 tail @tail8_target(%a0, %a1, %a2, %a3, %a4, %a5, %a6, %a7)
  ret %r
}

func @tail8f_target(%f0: f64, %f1: f64, %f2: f64, %f3: f64, %f4: f64, %f5: f64, %f6: f64, %f7: f64) -> f64 {
entry:
  %s0 = fadd.f64 %f0, %f1
  %s1 = fadd.f64 %f2, %f3
  %s2 = fadd.f64 %f4, %f5
  %s3 = fadd.f64 %f6, %f7
  %t0 = fadd.f64 %s0, %s1
  %t1 = fadd.f64 %s2, %s3
  %r = fadd.f64 %t0, %t1
  ret %r
}

func @tail8f_caller(%f0: f64, %f1: f64, %f2: f64, %f3: f64, %f4: f64, %f5: f64, %f6: f64, %f7: f64) -> f64 {
entry:
  %r = call.f64 tail @tail8f_target(%f0, %f1, %f2, %f3, %f4, %f5, %f6, %f7)
  ret %r
}

func @set_one(%p: ptr) -> void {
entry:
  %one = const.i64 1
  store.i64 %p, %one, align 8
  ret
}

func @tail_void(%p: ptr) -> void {
entry:
  call.void tail @set_one(%p)
  ret
}

func @apply_tail(%f: ptr, %x: i64) -> i64 {
entry:
  %r = call.i64 tail %f(%x)
  ret %r
}

callconv @vm_tail on aarch64 {
  args: x19 x20 x21
  returns: x1
  preserved: none
  stack: align 16, no red zone
}

func callconv @vm_tail @vm_sum_tail(%n: i64, %acc: i64) -> i64 {
entry:
  %zero = const.i64 0
  %done = icmp.sle.i64 %n, %zero
  brif %done, base, step

base:
  ret %acc

step:
  %one = const.i64 1
  %n1 = sub.i64 %n, %one
  %acc1 = add.i64 %acc, %n
  %r = call.i64 callconv @vm_tail tail @vm_sum_tail(%n1, %acc1)
  ret %r
}

func @call_vm_sum_tail(%n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %r = call.i64 callconv @vm_tail @vm_sum_tail(%n, %zero)
  ret %r
}

func callconv @vm_tail @vm_sum_indirect(%self: ptr, %n: i64, %acc: i64) -> i64 {
entry:
  %zero = const.i64 0
  %done = icmp.sle.i64 %n, %zero
  brif %done, base, step

base:
  ret %acc

step:
  %one = const.i64 1
  %n1 = sub.i64 %n, %one
  %acc1 = add.i64 %acc, %n
  %r = call.i64 callconv @vm_tail tail %self(%self, %n1, %acc1)
  ret %r
}

func @call_vm_sum_indirect(%self: ptr, %n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %r = call.i64 callconv @vm_tail @vm_sum_indirect(%self, %n, %zero)
  ret %r
}

callconv @vm_c on aarch64 {
  args: x9
  returns: x0
  preserved: none
  stack: align 16, no red zone
}

func callconv @vm_c @vm_c_callee(%x: i64) -> i64 {
entry:
  %one = const.i64 1
  %r = add.i64 %x, %one
  ret %r
}

func @c_tail_custom(%x: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm_c tail @vm_c_callee(%x)
  ret %r
}

func @c_inc(%x: i64) -> i64 {
entry:
  %two = const.i64 2
  %r = add.i64 %x, %two
  ret %r
}

func callconv @vm_c @custom_tail_c(%x: i64) -> i64 {
entry:
  %r = call.i64 tail @c_inc(%x)
  ret %r
}

func @call_custom_tail_c(%x: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm_c @custom_tail_c(%x)
  ret %r
}

func @framed_leaf(%a: i64, %b: i64) -> i64 {
entry:
  %k = const.i64 1000
  %hi = mul.i64 %a, %k
  %r = add.i64 %hi, %b
  ret %r
}

func @framed_tail(%n: i64) -> i64 {
entry:
  %buf = alloca.i64 4, align 8
  store.i64 %buf, %n
  %one = const.i64 1
  %next = add.i64 %n, %one
  %v = load.i64 %buf
  %r = call.i64 tail @framed_leaf(%v, %next)
  ret %r
}
