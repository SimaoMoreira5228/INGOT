# INGOT

A compiler backend. You hand it IR, it hands you machine code, and it tries hard not to make you wait.

It does x86-64, AArch64 and RISC-V. You can use it as a library through the C API in `include/ingot.h`, or poke at it from the command line.

## Try it

```sh
zig build -Doptimize=ReleaseFast
```

Save this as `sum.ig`:

```
func @sum(%n: i64) -> i64 {
entry:
  %zero = const.i64 0
  %one = const.i64 1
  br loop(%zero, %zero)
loop(%i: i64, %total: i64):
  %more = icmp.slt.i64 %i, %n
  brif %more, body, done
body:
  %next_total = add.i64 %total, %i
  %next_i = add.i64 %i, %one
  br loop(%next_i, %next_total)
done:
  ret %total
}
```

Then run it, or turn it into an object file:

```sh
zig-out/bin/ingot run -O2 --func sum sum.ig -- 10
zig-out/bin/ingot compile -O2 sum.ig -o sum.o
```

No phi nodes. Blocks take arguments instead, which is why `loop` looks like a function.

There's also an interpreter, a JIT, a `diff` command that checks the two against each other, and `explain --why-not inlined` for when you want to know why it didn't do the obvious thing.

## How fast is it?

The fair way to ask is to compile real C with it (that's what [Crucible](https://github.com/SimaoMoreira5228/crucible) is for) and put it next to gcc, both at `-O2`. For run speed, 1.00 means we tie. Higher is better.

| Program | Run speed | Code size | Compile time |
|---|---:|---:|---:|
| BLAKE3, SIMD | 1.05 | 2.07x | 0.30x |
| xxHash | 0.92 to 1.05 | 1.65x | 0.25x |
| miniz | 0.88 | 1.75x | 0.24x |
| cJSON | 0.87 | 1.44x | 0.18x |
| BLAKE3, portable | 0.85 | 1.95x | 0.32x |
| zlib | 0.71 to 0.83 | 1.63x | 0.25x |
| yyjson | 0.72 | 1.67x | 0.43x |
| Lua | 0.68 | 1.48x | 0.21x |
| zstd | 0.64 to 0.71 | 1.26x | 0.20x |
| lz4 | 0.63 to 0.80 | 1.38x | 0.20x |
| SQLite | 0.64 | 1.30x | 0.18x |
| CoreMark | 0.55 | 1.35x | 0.26x |

So compiling is usually three to five times quicker. The code it makes is slower and bigger, sometimes a little, sometimes a lot. CoreMark hurts the most. Register allocation is a big part of that, and it's being worked on.

These are from one old Haswell Xeon. Yours will differ.

## Status

Young. Things change and break, on purpose, with no compatibility promises yet. If it miscompiles something, that's the most interesting bug you can send.
