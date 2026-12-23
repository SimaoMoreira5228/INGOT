global @gc_slot: i64 = 0

func @ingot_gc_poll() -> void {
entry:
  ret
}

func @gc_roundtrip(%p: ref) -> ref gc "toy" {
entry:
  %slot = global.addr @gc_slot
  gc.store_ref %slot, %p
  %loaded = gc.load_ref %slot
  %off = const.i64 8
  %derived = ref.derive %loaded, %off
  safepoint.poll
  ret %derived
}
