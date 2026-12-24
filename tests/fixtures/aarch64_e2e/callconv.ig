callconv @vm on aarch64 {
  args: x19 x20 x21
  fp_args: v2 v3
  returns: x1 x2 v1
  preserved: none
  stack: align 16, no red zone
}

func callconv @vm @vm_add(%a: i64, %b: i64) -> i64 {
entry:
  %r = add.i64 %a, %b
  ret %r
}

func callconv @vm @vm_compose(%a: i64, %b: i64, %c: i64) -> i64 {
entry:
  %x = call.i64 callconv @vm @vm_add(%a, %b)
  %y = call.i64 callconv @vm @vm_add(%x, %c)
  ret %y
}

func callconv @vm @vm_fp_scale(%x: f64, %scale: f64) -> f64 {
entry:
  %r = fmul.f64 %x, %scale
  ret %r
}

func callconv @vm @vm_fp_mix(%x: f64, %y: f64, %k: i64) -> f64 {
entry:
  %s = fadd.f64 %x, %y
  %kf = sitofp.f64 %k
  %adj = fmul.f64 %s, %kf
  %r = call.f64 callconv @vm @vm_fp_scale(%adj, %x)
  ret %r
}

func callconv @vm @vm_indirect(%fn: ptr, %a: i64, %b: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm %fn(%a, %b)
  ret %r
}

func callconv @vm @vm_void_helper(%x: i64, %p: ptr) -> void {
entry:
  store.i64 %p, %x, align 8
  ret
}

func callconv @vm @vm_void_call(%x: i64, %p: ptr) -> void {
entry:
  call.void callconv @vm @vm_void_helper(%x, %p)
  ret
}

func @call_vm_add(%a: i64, %b: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm @vm_add(%a, %b)
  ret %r
}

func @call_vm_compose(%a: i64, %b: i64, %c: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm @vm_compose(%a, %b, %c)
  ret %r
}

func @call_vm_fp_mix(%x: f64, %y: f64, %k: i64) -> f64 {
entry:
  %r = call.f64 callconv @vm @vm_fp_mix(%x, %y, %k)
  ret %r
}

func @call_vm_indirect(%fn: ptr, %a: i64, %b: i64) -> i64 {
entry:
  %r = call.i64 callconv @vm @vm_indirect(%fn, %a, %b)
  ret %r
}

func @call_vm_void(%x: i64, %p: ptr) -> void {
entry:
  call.void callconv @vm @vm_void_call(%x, %p)
  ret
}

callconv @clob9 on aarch64 {
  returns: x9
  preserved: none
}

callconv @set9 on aarch64 {
  returns: x9
  preserved: none
}

callconv @probe9 on aarch64 {
  args: x9
  returns: x1
  preserved: none
}

callconv @pres on aarch64 {
  args: x19
  returns: x1
  preserved: x2 x9 x10 v8
  stack: align 32, no red zone
}

callconv @observe on aarch64 {
  args: x19 x20
  returns: x1
  preserved: none
}

callconv @clobv8 on aarch64 {
  returns: v8
  preserved: none
}

callconv @setv8 on aarch64 {
  returns: v8
  preserved: none
}

callconv @probev8 on aarch64 {
  fp_args: v8
  returns: v1
  preserved: none
}

callconv @pres_fp on aarch64 {
  fp_args: v2
  returns: v1
  preserved: x9 v8
  stack: align 32, no red zone
}

callconv @observe_fp on aarch64 {
  args: x19
  fp_args: v2
  returns: v1
  preserved: none
}

func callconv @clob9 @clob9_fn() -> i64 {
entry:
  %c = const.i64 1337
  ret %c
}

func callconv @set9 @set9_fn() -> i64 {
entry:
  %c = const.i64 42
  ret %c
}

func callconv @probe9 @probe9_fn(%v: i64) -> i64 {
entry:
  ret %v
}

func callconv @pres @pres_compute(%x: i64) -> i64 {
entry:
  %c = call.i64 callconv @clob9 @clob9_fn()
  ret %x
}

func callconv @observe @observe_fn(%probe: ptr, %value: i64) -> i64 {
entry:
  %ignored = call.i64 callconv @set9 @set9_fn()
  %r = call.i64 callconv @pres @pres_compute(%value)
  %seen = call.i64 callconv @probe9 %probe()
  ret %seen
}

func @call_observe(%probe: ptr, %value: i64) -> i64 {
entry:
  %r = call.i64 callconv @observe @observe_fn(%probe, %value)
  ret %r
}

func callconv @clobv8 @clobv8_fn() -> f64 {
entry:
  %c = const.f64 9.5
  ret %c
}

func callconv @setv8 @setv8_fn() -> f64 {
entry:
  %c = const.f64 2.5
  ret %c
}

func callconv @probev8 @probev8_fn(%v: f64) -> f64 {
entry:
  ret %v
}

func callconv @pres_fp @pres_fp_compute(%x: f64) -> f64 {
entry:
  %c = call.f64 callconv @clobv8 @clobv8_fn()
  ret %x
}

func callconv @observe_fp @observe_fp_fn(%probe: ptr, %value: f64) -> f64 {
entry:
  %ignored = call.f64 callconv @setv8 @setv8_fn()
  %r = call.f64 callconv @pres_fp @pres_fp_compute(%value)
  %seen = call.f64 callconv @probev8 %probe()
  ret %seen
}

func @call_observe_fp(%probe: ptr, %value: f64) -> f64 {
entry:
  %r = call.f64 callconv @observe_fp @observe_fp_fn(%probe, %value)
  ret %r
}

callconv @hop on aarch64 {
  args: x19 x20 x21 x22
  returns: x23
  preserved: x24 x10
  stack: align 16, no red zone
}

func callconv @hop @hop_step(%n: i64, %acc: i64, %next: ptr, %self: ptr) -> i64 {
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
  %r = call.i64 callconv @hop tail %next(%n1, %acc1, %self, %next)
  ret %r
}

func @hop_sum(%n: i64, %fn: ptr) -> i64 {
entry:
  %zero = const.i64 0
  %x = add.i64 %n, %n
  %y = mul.i64 %n, %n
  %r = call.i64 callconv @hop %fn(%n, %zero, %fn, %fn)
  %s = add.i64 %r, %x
  %t = add.i64 %s, %y
  ret %t
}
