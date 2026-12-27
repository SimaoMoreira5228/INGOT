func @arithmetic(%a: x87, %b: x87, %out: ptr) -> void {
entry:
  %sum = fadd.x87 %a, %b
  %difference = fsub.x87 %a, %b
  %product = fmul.x87 %a, %b
  %quotient = fdiv.x87 %a, %b
  %negated = fneg.x87 %a
  %magnitude = fabs.x87 %a
  %o1 = const.i64 16
  %o2 = const.i64 32
  %o3 = const.i64 48
  %o4 = const.i64 64
  %o5 = const.i64 80
  store.x87 %out, %sum
  %p1 = ptradd %out, %o1
  store.x87 %p1, %difference
  %p2 = ptradd %out, %o2
  store.x87 %p2, %product
  %p3 = ptradd %out, %o3
  store.x87 %p3, %quotient
  %p4 = ptradd %out, %o4
  store.x87 %p4, %negated
  %p5 = ptradd %out, %o5
  store.x87 %p5, %magnitude
  ret
}

func @less(%a: x87, %b: x87) -> x87 {
entry:
  %c = fcmp.olt.x87 %a, %b
  %r = select %c, %a, %b
  ret %r
}

func @unordered(%a: x87, %b: x87) -> i32 {
entry:
  %c = fcmp.uno.x87 %a, %b
  %r = zext.i32 %c
  ret %r
}

func @swapping(%a: x87, %b: x87, %n: i64) -> x87 {
entry:
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%a, %b, %n)
loop(%x: x87, %y: x87, %i: i64):
  %more = icmp.sgt.i64 %i, %zero
  brif %more, body, done
body:
  %next = sub.i64 %i, %one
  br loop(%y, %x, %next)
done:
  %r = fsub.x87 %x, %y
  ret %r
}

func @from_integers(%s: i64, %u: i64, %n: i32, %out: ptr) -> void {
entry:
  %a = sitofp.x87 %s
  %b = uitofp.x87 %u
  %c = sitofp.x87 %n
  %d = uitofp.x87 %n
  %o1 = const.i64 16
  %o2 = const.i64 32
  %o3 = const.i64 48
  store.x87 %out, %a
  %p1 = ptradd %out, %o1
  store.x87 %p1, %b
  %p2 = ptradd %out, %o2
  store.x87 %p2, %c
  %p3 = ptradd %out, %o3
  store.x87 %p3, %d
  ret
}

func @to_signed(%a: x87) -> i64 {
entry:
  %r = fptosi.i64 %a
  ret %r
}

func @to_unsigned(%a: x87) -> i64 {
entry:
  %r = fptoui.i64 %a
  ret %r
}

func @to_unsigned32(%a: x87) -> i32 {
entry:
  %r = fptoui.i32 %a
  ret %r
}

func @narrow(%a: x87) -> f64 {
entry:
  %r = fptrunc.f64 %a
  ret %r
}

func @widen(%a: f32, %b: f64) -> x87 {
entry:
  %x = fpext.x87 %a
  %y = fpext.x87 %b
  %r = fadd.x87 %x, %y
  ret %r
}

func @constant() -> x87 {
entry:
  %bits = const.i80 0x3fff8ccccccccccccccd
  %r = bitcast.x87 %bits
  ret %r
}

func @calls_host(%a: x87, %b: x87) -> x87 {
entry:
  %k = const.i64 3
  %first = call.x87 @host(%a, %k, %b)
  %unused = call.x87 @host(%b, %k, %a)
  %second = call.x87 @host(%first, %k, %a)
  %r = fadd.x87 %first, %second
  ret %r
}

func @variadic(%n: i64, ...) -> x87 {
entry:
  %ap = alloca.i64 32, align 16
  %zero = const.i64 0
  %one = const.i64 1
  %bits = const.i80 0
  %start = bitcast.x87 %bits
  va_start %ap
  br loop(%zero, %start)
loop(%i: i64, %total: x87):
  %more = icmp.slt.i64 %i, %n
  brif %more, body, done
body:
  %k = va_arg.i64 %ap
  %x = va_arg.x87 %ap
  %scale = sitofp.x87 %k
  %term = fmul.x87 %scale, %x
  %sum = fadd.x87 %total, %term
  %next = add.i64 %i, %one
  br loop(%next, %sum)
done:
  ret %total
}
