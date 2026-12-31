func @f32_olt_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.olt.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_olt_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.olt.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_olt_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.olt.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_olt_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.olt.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_olt_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.olt.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_ole_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ole.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_ole_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ole.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_ole_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ole.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_ole_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ole.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_ole_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.ole.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_ogt_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ogt.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_ogt_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ogt.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_ogt_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ogt.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_ogt_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ogt.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_ogt_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.ogt.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_oge_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oge.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_oge_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oge.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_oge_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oge.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_oge_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oge.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_oge_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.oge.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_oeq_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oeq.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_oeq_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oeq.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_oeq_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oeq.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_oeq_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.oeq.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_oeq_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.oeq.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_ne_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ne.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_ne_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ne.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_ne_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ne.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_ne_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ne.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_ne_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.ne.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_one_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.one.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_one_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.one.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_one_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.one.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_one_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.one.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_one_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.one.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_ord_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ord.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_ord_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ord.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_ord_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ord.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_ord_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.ord.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_ord_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.ord.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_uno_ab(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.uno.f32 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f32_uno_ba(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.uno.f32 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f32_uno_cd(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.uno.f32 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f32_uno_br(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %t = fcmp.uno.f32 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f32_uno_zero(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %k = const.f32 0.0
  %t = fcmp.uno.f32 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f32_neg(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %r = fneg.f32 %a
  ret %r
}

func @f32_abs(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %r = fabs.f32 %a
  ret %r
}

func @f32_poly(%a: f32, %b: f32, %c: f32, %d: f32) -> f32 {
entry:
  %two = const.f32 2.0
  %three = const.f32 3.0
  %zero = const.f32 0.0
  %m = fmul.f32 %two, %a
  %s = fsub.f32 %m, %three
  %q = fdiv.f32 %s, %three
  %v = fsub.f32 %three, %q
  %r = fadd.f32 %zero, %v
  ret %r
}

func @f64_olt_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.olt.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_olt_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.olt.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_olt_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.olt.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_olt_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.olt.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_olt_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.olt.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_ole_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ole.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_ole_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ole.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_ole_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ole.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_ole_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ole.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_ole_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.ole.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_ogt_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ogt.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_ogt_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ogt.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_ogt_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ogt.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_ogt_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ogt.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_ogt_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.ogt.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_oge_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oge.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_oge_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oge.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_oge_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oge.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_oge_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oge.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_oge_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.oge.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_oeq_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oeq.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_oeq_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oeq.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_oeq_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oeq.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_oeq_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.oeq.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_oeq_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.oeq.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_ne_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ne.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_ne_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ne.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_ne_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ne.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_ne_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ne.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_ne_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.ne.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_one_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.one.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_one_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.one.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_one_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.one.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_one_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.one.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_one_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.one.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_ord_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ord.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_ord_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ord.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_ord_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ord.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_ord_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.ord.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_ord_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.ord.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_uno_ab(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.uno.f64 %a, %b
  %r = select %t, %a, %b
  ret %r
}

func @f64_uno_ba(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.uno.f64 %a, %b
  %r = select %t, %b, %a
  ret %r
}

func @f64_uno_cd(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.uno.f64 %a, %b
  %r = select %t, %c, %d
  ret %r
}

func @f64_uno_br(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %t = fcmp.uno.f64 %a, %b
  brif %t, yes, no
yes:
  ret %c
no:
  ret %d
}

func @f64_uno_zero(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %k = const.f64 0.0
  %t = fcmp.uno.f64 %a, %k
  %r = select %t, %c, %d
  ret %r
}

func @f64_neg(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %r = fneg.f64 %a
  ret %r
}

func @f64_abs(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %r = fabs.f64 %a
  ret %r
}

func @f64_poly(%a: f64, %b: f64, %c: f64, %d: f64) -> f64 {
entry:
  %two = const.f64 2.0
  %three = const.f64 3.0
  %zero = const.f64 0.0
  %m = fmul.f64 %two, %a
  %s = fsub.f64 %m, %three
  %q = fdiv.f64 %s, %three
  %v = fsub.f64 %three, %q
  %r = fadd.f64 %zero, %v
  ret %r
}
