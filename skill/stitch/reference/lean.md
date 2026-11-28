# Lean harnesses

Stubs are definitions declared with `endpoint`. Their argument and result types are the
signature. Lean compiles the library and the harness to C; `stitch build` compiles that C with
AddressSanitizer and coverage instrumentation, and the fuzzer runs the stubs in its own process.
The library chooses the Lean version (its `lean-toolchain`); v4.12.0 and v4.36.0 are tested.

## Project setup

```sh
stitch init mylib --lang lean --git https://github.com/me/mylib --rev v1.2.0
cd mylib
```

`Dockerfile`: put the package source at `/src` and build it once. elan installs the Lean version
named in `/src/lean-toolchain`. The harness package depends on `/src` by path.

```dockerfile
ARG STITCH_BASE
FROM ${STITCH_BASE}
COPY --from=source . /src
RUN cd /src && lake build && chmod -R a+rwX /src /opt/elan
```

`stitch.toml`: the harness package's dependencies, written as the `[[require]]` entries of a
`lakefile.toml`. `stitch init` adds one on `/src`; name it after the library's Lake package
(`name` in `/src/lakefile.toml`, `package` in `/src/lakefile.lean`).

```toml
[project]
name = "mylib"
language = "lean"

[source]
git = "https://github.com/me/mylib"
rev = "v1.2.0"

[lean.dependencies]
mylib = { path = "/src" }
# batteries = { git = "https://github.com/leanprover-community/batteries", rev = "v4.36.0" }

[lean]
# toolchain = "leanprover/lean4:v4.36.0"   # default: /src/lean-toolchain
# no_instrument = ["Mylib.Tables"]         # modules compiled without instrumentation
# instrument = ["Mylib"]                   # only these modules (and the harness)
# cflags = [], ldflags = ["-lz"]           # for the generated C and the link (C libraries the library binds)

[fuzz]
timeout_ms = 2000
```

Every module the harness imports is instrumented, except Lean's own libraries (`Init`, `Std`,
`Lean`) and the Stitch package. Hot code that is not what you are testing (field arithmetic, hash
functions, lookup tables) runs several times faster without instrumentation: list its modules
under `no_instrument`. Bugs in them still crash; their coverage does not guide the fuzzer.

## Files

```
harness/
  Stubs.lean           every harness/**/*.lean file is a module of the harness package
  Wallet/Spend.lean    the module Wallet.Spend (`import Wallet.Spend` from another harness file)
  data/KvText/         seeds/, *.dict for the KvText data type
```

A harness file is named like a Lean module (letters, digits, `_`), and its name must differ from
the library's modules: `harness/Kv.lean` would hide the library's `Kv`.

## A complete example

Each stub is `endpoint name (args) : Stub ρ := body`: an ordinary definition called `name`,
registered as the stub `name`. Write it at the top level of the file (not inside a `namespace`),
after `open Stitch` (the command belongs to that namespace). Without a type, the stub is a
`Stub Unit`. An argument the body does not use can be `(_ : UInt8)`.

```lean
import Stitch
import Kv
open Stitch

instance : Object Kv.Store := ⟨"Store"⟩            -- object type

structure KvText                                    -- data type with a decoder
instance : Decoded KvText String where
  name := "KvText"
  decode s := do
    let mut lines : Array String := #[]
    while ← s.more do
      lines := lines.push s!"{← s.token}={← s.str 12}"
    return "\n".intercalate lines.toList

endpoint load (text : Str 256 KvText) : Stub (New Kv.Store) := do
  return ⟨← Kv.load text.val⟩                       -- an `Except String` error is a bail

endpoint put (st : Borrow Kv.Store) (key : Str 16) (value : Str 32) := do
  st.set (← st.val.put key.val value.val)           -- the new value replaces the stored object

endpoint remove_one (st : Borrow Kv.Store) (s : Choices 8) := do
  let keys := st.val.items.map (·.1)
  require (!keys.isEmpty) "empty store"
  st.set (st.val.remove (← s.source.pick keys))     -- pick an existing key

endpoint roundtrip (st : Borrow Kv.Store) := do
  let again ← Kv.load st.val.dump
  check (again.items == st.val.items) "dump/load roundtrip"   -- a bug if false
```

`Stub` is `IO` with `bail` and `check`: a stub's body is a `do` block, and `IO` actions run in it
as they are.

Lean erases a pure computation whose result is not used, so a stub that only calls a pure
function would test nothing. Hand the result to `use`, which computes it and drops it:

```lean
endpoint byte_at (st : Borrow Kv.Store) (key : Str 16) (i : Between 0 64) := do
  use (st.val.byteAt key.val i.val.toNat)           -- not: let _ := st.val.byteAt ...
```

A result that is stored with `set`, returned, checked or printed is used already.

## Objects

```lean
instance : Object Kv.Store := ⟨"Store"⟩            -- any Lean type; the name is the object type's
instance : Object ByteArray := ⟨"Buf"⟩
```

| Type | Meaning |
|---|---|
| `Borrow σ` | uses an object; it stays available. `.val` is its value when the call started |
| `x.set v`, `x.modify f` | on a `Borrow`: replace or change the stored object |
| `x.get` | on a `Borrow`: the stored object now (after `set` or `modify`) |
| `Take σ` | consumes the object. `.val` is its value |
| `x.consume` | on a `Borrow`: the library took ownership in this call |
| `: Stub (New σ)` | produces an object: `return ⟨value⟩` |
| `: Stub (Option (New σ))` | optional output: `return none` for no object |
| `: Stub (Option (New σ) × Option (New τ))` | two outputs, each optional |
| `: Stub (NewWith σ)` | an object with attributes: `return (New.mk v).withInt "n" 0` |
| no type, or `: Stub Unit` | produces nothing |

Lean values do not change in place. A stub that "mutates" an object computes the new value and
stores it with `set`:

```lean
endpoint append (b : Borrow ByteArray) (x : UInt8) := do
  b.set (b.val.push x)
```

`b.val` is the value as it was when the call began, and a second reference to it, so
`b.val.push x` copies the array. `b.modify (·.push x)` is the same update in one step (it can
copy too, while `b.val` is still held). Where the copy matters, make the object a mutable handle.

A mutable handle (`IO.Ref`, a pointer to a C object) is an object like any other; the stub
mutates it through the handle and needs no `set`.

## Fuzzed parameters

| Type | Value |
|---|---|
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | unsigned integer |
| `Int` | signed 64-bit integer |
| `Float`, `Bool` | float, bool |
| `Between lo hi` | `Int` in lo...hi (`.val`) |
| `Pick n` | index in 0..<n (`.val`), to choose one of n alternatives |
| `Str max` | `String` of at most `max` bytes, invalid UTF-8 replaced (`.val`) |
| `Str max T` | the same, of data type `T` |
| `Bytes max`, `Bytes max T` | `ByteArray` (`.val`) |
| `FilePath max`, `FilePath max T` | path of a temporary file holding the data (`.path`) |
| `Val T max` | the value `T`'s decoder returns, any type (`.val`) |
| `Choices max` | a `Source` for choices inside the stub (`.source`) |

```lean
endpoint child_text (doc : Borrow Doc) (part : Pick 2) (i : Between 0 8) := do
  let el := if part.val == 0 then doc.val.head else doc.val.body
  let kid ← orBail el.children[i.val.toNat]? "no such child"
  use kid.text
```

A stub takes any number of arguments.

## Bail, require, check

```lean
bail "reason"                        -- stop this call; not a bug
require cond "reason"                -- bail unless cond
check cond "what"                    -- a bug if false: "check failed: what"
let v ← orBail (xs[i]?) "no such x"  -- the value of an Option, or a bail
let v ← orBailE (parse text)         -- the value of an Except ε, or a bail with the error (ToString ε)
log s!"n={n}"                        -- printed by `stitch exec --trace`
initialize Stitch.atStart do ...     -- runs once per process, before the first program
```

`let st ← Kv.load text` works directly when the error type is `String`: an `Except String` error
is a bail, since it is how pure Lean APIs report invalid input. An `IO` error thrown by an action
the stub runs is a bail too ("threw: ..."). `try ... catch` in a stub catches a `Stitch.Stop`
(`.bail reason`, `.failed what`, `.io error`).

These are bugs:

- a panic: `arr[i]!` out of bounds, `get!` of `none`, `head!` of an empty list, `panic!`,
  `unreachable!`, a failed `assert!`. The crash kind is the panic's message, such as
  "panic: index out of bounds". The harness runs with `LEAN_ABORT_ON_PANIC=1`; without it Lean
  prints the message and continues with a default value.
- stack exhaustion (unbounded recursion): `stack-overflow`, grouped by stub;
- AddressSanitizer reports in C code the library binds (`@[extern]`);
- a failed `check`;
- a program that runs past `timeout_ms`.

Lean does not check integer overflow: `UInt64` arithmetic wraps and `Nat` grows. A `Nat` that
grows without bound shows up as a timeout or as memory exhaustion.

Crash stacks name the C functions Lean generates, one per definition:
`lp_<package>_<name with _ for .>` in `<Module>.c`, so `lp_kv_Kv_load Kv.c:1431` is `Kv.load`.
Specializations and local functions carry suffixes (`_spec__0`, `___lam__1`, `_loop`).

Tasks (`Task.spawn`, `IO.asTask`) run where they are spawned, on the calling thread: the harness
does not start Lean's task manager, so programs are deterministic and the fuzzer can fork.

## Attributes

`Borrow` and `Take` values store integers and text:

```lean
endpoint add_child (doc : Borrow Doc) (tag : Str 16) := do
  doc.set (doc.val.append tag.val)
  setInt doc "children" (((← getInt doc "children").getD 0) + 1)
```

| Function | Does |
|---|---|
| `setInt x key v`, `setStr x key v` | store a value |
| `getInt x key`, `getStr x key` | read it; `none` and reported by `stitch probe` if missing |
| `hasAttr x key`, `delAttr x key` | test, remove |
| `(New.mk v).withInt key n`, `.withStr key s` | a new object with attributes (`Stub (NewWith σ)`) |
| `globalSet key v`, `globalGet key` | program-wide integers, reset for every program |

Use `hasAttr` first when a missing key is normal, so `stitch probe` does not report it.

## Data types and decoders

Tag a `Str`, `Bytes` or `FilePath` parameter with a data type, and create `harness/data/<Name>/`
with `seeds/` (sample inputs) and `*.dict` files (one quoted token per line). A data type is a
type with an instance:

```lean
structure HtmlText
instance : DataType HtmlText := ⟨"HtmlText", none⟩      -- seeds and tokens only

structure KvText
instance : Decoded KvText String where                  -- with a decoder
  name := "KvText"
  decode s := do ...
```

`stitch sample KvText -n 5` prints values the decoder makes.

A decoder can return any type. Take the value as `Val T max`, and build decoders on each other
with `s.draw T`. The engine and `stitch sample` show a `String` as its text, a `ByteArray` as its
bytes and any other value by `toString` (`Val T max` requires a `ToString` or `Stitch.Shown` instance).

```lean
structure Pair
instance : Decoded Pair (String × String) where
  name := "Pair"
  decode s := do
    let key ← if ← s.coin 0.3 then s.token else s.str 8
    return (key, ← s.str 12)

structure Pairs
instance : Decoded Pairs (Array (String × String)) where
  name := "Pairs"
  decode s := do
    let mut out := #[]
    while ← s.more do
      out := out.push (← s.draw Pair)
    return out

endpoint put_all (st : Borrow Kv.Store) (kvs : Val Pairs 256) := do
  let mut cur := st.val
  for (k, v) in kvs.val do
    cur ← cur.put k v
  st.set cur
```

`Source` functions (all in `IO`):

| Function | Returns |
|---|---|
| `s.u8` .. `s.u64`, `s.i64`, `s.f64` | a number |
| `s.range lo hi` | `Int` in lo...hi |
| `s.choice n` | index in 0..<n |
| `s.pick array` | one element |
| `s.coin p` | true with probability about p (default 0.5) |
| `s.more` | loop condition: `while ← s.more do ...` |
| `s.f64In lo hi` | finite float in lo...hi |
| `s.str max`, `s.bytes max` | text or bytes of at most `max` bytes |
| `s.fixed n` | exactly n bytes |
| `s.rest` | every byte that is left |
| `s.token` | often a token from the data type's `.dict` files; otherwise (and once mutated) any text, like `str`: check it when the input must be one of the tokens (or use `pick`) |
| `s.draw T` | a value from `T`'s decoder |

## Reproducers

`stitch write c1` writes `.stitch/standalone/c1/repro.lean`, a `main` for the harness package
that calls each stub with its recorded arguments:

```lean
def main : IO UInt32 := reproMain do
  -- #0 load(text)
  let store0 ← obj (← call 0 "load" (load ⟨"tmp=1"⟩))
  -- #1 remove(st=store0, key)
  let _ ← call 1 "remove" (remove (← store0.borrow) ⟨"tmp"⟩)
```

Shrink a copy to plain library code and check it after each edit:

```sh
cp .stitch/standalone/c1/repro.lean .stitch/standalone/c1/min.lean
stitch try .stitch/standalone/c1/min.lean
```

A finished reproducer is a program with a `main` that uses the result, so the call is not
optimized away:

```lean
import Kv

def main : IO Unit := do
  match Kv.load "k=#!x" with                -- indexes past the end of the split value
  | .ok st => IO.println st.dump
  | .error e => IO.println e
```

`stitch try` builds the file in the harness package and compares the panic or ASan report with
the original crash. `stitch report` builds it with plain `lake build` against the library and
runs it with `LEAN_ABORT_ON_PANIC=1`. Details: `stitch guide reproducers`.

## Coverage

`stitch cov` compiles the generated C again with clang's source-based coverage (no sanitizers)
and replays the corpus with llvm-cov. Lines, functions and branches are those of the generated C
in `.lake/build/ir/<Module>.c`: one C function per Lean definition (plus its specializations),
named as in crash stacks. `[lean] no_instrument` modules are measured too.
