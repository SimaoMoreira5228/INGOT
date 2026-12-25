gcstrategy "toy" {
  poll: @ingot_gc_poll
  load: @ingot_gc_load_barrier when @ingot_gc_load_barrier_active
  store: @ingot_gc_store_barrier when @ingot_gc_store_barrier_active
}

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
