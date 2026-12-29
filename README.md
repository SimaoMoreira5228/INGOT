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
| BLAKE3, SIMD | 1.11 | 1.75x | 0.71x |
| xxHash | 0.95 to 1.03 | 1.22x | 0.18x |
| miniz | 0.88 | 1.94x | 0.24x |
| cJSON | 0.87 | 1.74x | 0.13x |
| BLAKE3, portable | 0.84 | 1.51x | 0.30x |
| zlib | 0.72 to 0.76 | 1.77x | 0.22x |
| yyjson | 0.71 | 1.79x | 0.48x |
| zstd | 0.66 to 0.69 | 1.40x | 0.22x |
| lz4 | 0.56 to 0.83 | 1.31x | 0.20x |
| SQLite | 0.63 | 1.53x | 0.19x |
| Lua | 0.57 | 1.70x | 0.20x |
| CoreMark | 0.53 | 1.47x | 0.25x |

So compiling is usually four or five times quicker. The code it makes is slower and bigger, sometimes a little, sometimes a lot. Lua and CoreMark hurt. Register allocation is a big part of that, and it's being worked on.

These are from one old Haswell Xeon. Yours will differ.

## Status

Young. Things change and break, on purpose, with no compatibility promises yet. If it miscompiles something, that's the most interesting bug you can send.
