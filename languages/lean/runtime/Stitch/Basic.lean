/-
The harness API: control (`bail`, `require`, `check`), `Source`, data types, objects, fuzzed
parameters and the classes that read a stub's signature from its type.
-/
import Stitch.FFI
import Stitch.Site

namespace Stitch

/-! ## Control -/

/-- Why a stub stopped early. -/
inductive Stop where
  /-- The API reported a failure; not a bug. The program continues. -/
  | bail (reason : String)
  /-- A failed oracle (`check`): a bug. -/
  | failed (what : String)
  /-- An `IO` error thrown in the stub: a bail (it is how `IO` APIs report failure). -/
  | io (error : IO.Error)

/-- The monad of a stub: `IO`, plus stopping with `bail` or a failed `check`. `IO` actions run in
it as they are. (It is `EIO Stop` and not `ExceptT Stop IO`: that one unfolds to an `IO` type, and
Lean would then read some `IO` calls as stubs returning an `Except`.) -/
abbrev Stub := EIO Stop

instance : MonadLift IO Stub := ⟨fun act => act.toEIO Stop.io⟩

/-- Stop this call; not a bug. -/
def bail {α : Type} (reason : String := "bail") : Stub α := throw (Stop.bail reason)

/-- Bail unless `cond` holds. -/
def require (cond : Bool) (reason : String := "requirement failed") : Stub Unit :=
  if cond then pure () else throw (Stop.bail reason)

/-- An oracle: a false condition is reported as a bug ("check failed: what"). -/
def check (cond : Bool) (what : String := "check") : Stub Unit :=
  if cond then pure () else throw (Stop.failed what)

/-- The value, or a bail. -/
def orBail {α : Type} (v : Option α) (reason : String := "none") : Stub α :=
  match v with
  | some a => pure a
  | none => throw (Stop.bail reason)

/-- The value, or a bail with the error: it is how pure Lean APIs report invalid input. -/
def orBailE {ε α : Type} [ToString ε] (v : Except ε α) : Stub α :=
  match v with
  | .ok a => pure a
  | .error e => throw (Stop.bail (toString e))

/-- An `Except String` error is a bail: `let st ← Kv.load text.val`. -/
instance : MonadLift (Except String) Stub where
  monadLift v := orBailE v

/-- Compute `a` and drop it. Lean erases a pure computation whose result is not used, so a stub
that only calls a pure function must hand the result to something: `use (st.val.byteAt key i)`. -/
def use {α : Type} (a : α) : IO Unit := FFI.use a

/-- Is this run traced (`stitch exec --trace`)? -/
def tracing : IO Bool := FFI.tracing ()

/-- Printed by `stitch exec --trace`. -/
def log (msg : String) : IO Unit := do
  if ← FFI.tracing () then FFI.log msg

/-! ## Integers and text across the C interface -/

/-- 64-bit two's complement of an integer. -/
def bits (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat

/-- The integer with this 64-bit two's complement. -/
def ofBits (u : UInt64) : Int :=
  if u.toNat < 9223372036854775808 then Int.ofNat u.toNat else Int.ofNat u.toNat - 18446744073709551616

private def scalar (n : Nat) : Char :=
  if n < 0xD800 || (0xE000 ≤ n && n ≤ 0x10FFFF) then Char.ofNat n else Char.ofNat 0xFFFD

/-- Decode from byte `i` on. `bad` is a function: a plain `let` would run the rest of the input
twice at every multi-byte character. -/
private partial def lossy (b : ByteArray) (i : Nat) (acc : String) : String :=
  if i ≥ b.size then acc else
  let c := (b.get! i).toNat
  let cont (j : Nat) : Option Nat :=
    if j < b.size && (b.get! j).toNat / 64 == 2 then some ((b.get! j).toNat % 64) else none
  let bad (_ : Unit) : String := lossy b (i + 1) (acc.push (Char.ofNat 0xFFFD))
  if c < 0x80 then lossy b (i + 1) (acc.push (Char.ofNat c))
  else if c / 32 == 6 then
    match cont (i + 1) with
    | some x =>
      let v := (c % 32) * 64 + x
      if v ≥ 0x80 then lossy b (i + 2) (acc.push (scalar v)) else bad ()
    | none => bad ()
  else if c / 16 == 14 then
    match cont (i + 1), cont (i + 2) with
    | some x, some y =>
      let v := ((c % 16) * 64 + x) * 64 + y
      if v ≥ 0x800 && !(0xD800 ≤ v && v < 0xE000) then lossy b (i + 3) (acc.push (scalar v)) else bad ()
    | _, _ => bad ()
  else if c / 8 == 30 then
    match cont (i + 1), cont (i + 2), cont (i + 3) with
    | some x, some y, some z =>
      let v := (((c % 8) * 64 + x) * 64 + y) * 64 + z
      if v ≥ 0x10000 && v ≤ 0x10FFFF then lossy b (i + 4) (acc.push (scalar v)) else bad ()
    | _, _, _ => bad ()
  else bad ()

/-- The bytes as text: UTF-8, each invalid byte replaced by U+FFFD. -/
def text (b : ByteArray) : String := lossy b 0 ""

private def loadLE (b : ByteArray) (n : Nat) : UInt64 := Id.run do
  let mut v : UInt64 := 0
  for i in [0:min n b.size] do
    v := v ||| ((b.get! i).toUInt64 <<< (UInt64.ofNat (8 * i)))
  return v

/-! ## Source -/

/-- Decisions inside decoders and stubs, read from the fuzzer's choice buffer (the C/C++ runtime's
encoding, so the engine's string-span and dictionary mutations apply). -/
structure Source where
  ptr : USize

/-- A data type with a decoder: builds a value from fuzzer choices. Take it as `Val τ max`
(any value), or as `Str max τ` / `Bytes max τ` when the value is text or bytes. -/
class Decoded (τ : Type) (α : outParam Type) where
  /-- The data type's name: seeds and `*.dict` tokens are in `harness/data/<name>/`. -/
  name : String
  decode : Source → IO α

namespace Source

def u8 (s : Source) : IO UInt8 := return (← FFI.srcUInt s.ptr 1).toUInt8
def u16 (s : Source) : IO UInt16 := return (← FFI.srcUInt s.ptr 2).toUInt16
def u32 (s : Source) : IO UInt32 := return (← FFI.srcUInt s.ptr 4).toUInt32
def u64 (s : Source) : IO UInt64 := FFI.srcUInt s.ptr 8
/-- A signed 64-bit integer. -/
def i64 (s : Source) : IO Int := return ofBits (← FFI.srcUInt s.ptr 8)
def f64 (s : Source) : IO Float := FFI.srcF64 s.ptr
/-- A finite Float in lo...hi (the value itself when its bits are in range). -/
def f64In (s : Source) (lo hi : Float) : IO Float := FFI.srcF64In s.ptr lo hi
/-- An integer in lo...hi (64-bit). -/
def range (s : Source) (lo hi : Int) : IO Int := return ofBits (← FFI.srcRange s.ptr (bits lo) (bits hi))
/-- An index in 0..<n (0 when n is 0). -/
def choice (s : Source) (n : Nat) : IO Nat :=
  if n == 0 then pure 0 else return (← s.range 0 (Int.ofNat (n - 1))).toNat
/-- One element (the default value of an empty array). -/
def pick {α : Type} [Inhabited α] (s : Source) (xs : Array α) : IO α := do
  if xs.isEmpty then return default
  return xs[← s.choice xs.size]!
/-- True with probability about `p`. -/
def coin (s : Source) (p : Float := 0.5) : IO Bool := FFI.srcCoin s.ptr p
/-- Loop condition: `while ← s.more do ...`; false once the buffer is exhausted. The call's
position in the file tells the engine one loop from another. -/
def more (s : Source) (site : UInt32 := by exact stitch_site%) : IO Bool := FFI.srcMore s.ptr site
/-- At most `max` bytes. -/
def bytes (s : Source) (max : Nat := 64) : IO ByteArray := FFI.srcBytes s.ptr (USize.ofNat max)
/-- Text of at most `max` bytes. -/
def str (s : Source) (max : Nat := 64) : IO String := return text (← FFI.srcStr s.ptr (USize.ofNat max))
/-- Often a token from the data type's `.dict` files; otherwise (and once mutated) any text. -/
def token (s : Source) : IO String := return text (← FFI.srcToken s.ptr)
/-- Exactly `n` bytes (zeros past the end of the input). -/
def fixed (s : Source) (n : Nat) : IO ByteArray := FFI.srcFixed s.ptr (USize.ofNat n)
/-- Every byte that is left. -/
def rest (s : Source) : IO ByteArray := FFI.srcRest s.ptr
def position (s : Source) : IO Nat := return (← FFI.srcPosition s.ptr).toNat
def remaining (s : Source) : IO Nat := return (← FFI.srcRemaining s.ptr).toNat
def exhausted (s : Source) : IO Bool := FFI.srcExhausted s.ptr
/-- A value of data type `τ`, drawn from this source by its decoder: decoders build on each other. -/
def draw {α : Type} (s : Source) (τ : Type) [Decoded τ α] : IO α := Decoded.decode τ s

/-- A source that replays recorded choices (reproducers). Free it with `free`. -/
def replay (choices : ByteArray) (cap : Nat) : IO Source :=
  return ⟨← FFI.sourceNew choices (USize.ofNat (max cap choices.size))⟩
def free (s : Source) : IO Unit := FFI.sourceFree s.ptr

end Source

/-! ## Data types -/

/-- What the engine (and `stitch sample`) sees of a decoded value: text, bytes, or `toString`. -/
class Shown (α : Type) where
  bytes : α → ByteArray

instance : Shown String := ⟨String.toUTF8⟩
instance : Shown ByteArray := ⟨id⟩
instance (priority := low) {α : Type} [ToString α] : Shown α := ⟨fun a => (toString a).toUTF8⟩

/-- A name for a kind of fuzzed value: seeds and `*.dict` tokens in `harness/data/<name>/`.
A `Decoded` type is one already. -/
class DataType (τ : Type) where
  name : String
  decoder : Option (Source → IO ByteArray) := none

/-- No data type: plain fuzzed bytes. -/
structure Plain

instance : DataType Plain := ⟨"", none⟩

instance (priority := low) {τ α : Type} [Decoded τ α] [Shown α] : DataType τ where
  name := Decoded.name τ
  decoder := some fun s => return Shown.bytes (← Decoded.decode τ s)

/-! ## Signatures -/

/-- One argument of a stub, as the engine sees it. -/
inductive ArgSpec where
  | object (type : String) (take : Bool)
  | param (kind size : UInt32) (signed : Bool) (lo hi : Int) (values : Array Int) (datatype : String)
      (decoder : Option (Source → IO ByteArray)) (ctype : String)

def ArgSpec.isObject : ArgSpec → Bool
  | .object .. => true
  | .param .. => false

/-- A running call. -/
structure Call where
  ctx : USize

/-- A type a stub can take. `make` gets the argument's index among the stub's objects, or among
its fuzzed parameters. -/
class Arg (α : Type) where
  spec : ArgSpec
  make : Call → UInt32 → IO α

/-! ## Objects -/

/-- An object type: `instance : Object Kv.Store := ⟨"Store"⟩`. -/
class Object (σ : Type) where
  name : String

/-- An object input that stays available after the call. `val` is its value when the call
started; `set` and `modify` change the stored object. -/
structure Borrow (σ : Type) where
  val : σ
  ref : IO.Ref σ

/-- An object input that the call consumes. -/
structure Take (σ : Type) where
  val : σ
  ref : IO.Ref σ

/-- A new object, returned by the stub: `return ⟨value⟩`. -/
structure New (σ : Type) where
  val : σ

instance {σ : Type} : Coe σ (New σ) := ⟨New.mk⟩

/-- A new object with attributes: `return (New.mk value).withInt "children" 0`. -/
structure NewWith (σ : Type) where
  val : σ
  ints : Array (String × Int) := #[]
  strs : Array (String × String) := #[]

/-- The object with an integer attribute. -/
def New.withInt {σ : Type} (n : New σ) (key : String) (v : Int) : NewWith σ := { val := n.val, ints := #[(key, v)] }
/-- The object with a text attribute. -/
def New.withStr {σ : Type} (n : New σ) (key : String) (v : String) : NewWith σ := { val := n.val, strs := #[(key, v)] }
def NewWith.withInt {σ : Type} (n : NewWith σ) (key : String) (v : Int) : NewWith σ := { n with ints := n.ints.push (key, v) }
def NewWith.withStr {σ : Type} (n : NewWith σ) (key : String) (v : String) : NewWith σ := { n with strs := n.strs.push (key, v) }

/-- Attributes: integers and text attached to an object (`stitch probe` reports keys read before
they are set). -/
class HasAttrs (β : Type) (σ : outParam Type) where
  ref : β → IO.Ref σ

instance {σ : Type} : HasAttrs (Borrow σ) σ := ⟨Borrow.ref⟩
instance {σ : Type} : HasAttrs (Take σ) σ := ⟨Take.ref⟩

section attrs
variable {β σ : Type} [HasAttrs β σ]

def setInt (x : β) (key : String) (v : Int) : IO Unit := FFI.attrSetInt (HasAttrs.ref x) key (bits v)
def setStr (x : β) (key : String) (v : String) : IO Unit := FFI.attrSetStr (HasAttrs.ref x) key v
/-- The integer stored under `key`; `none` (and reported by `stitch probe`) if missing. -/
def getInt (x : β) (key : String) : IO (Option Int) := do
  if ← FFI.attrIsInt (HasAttrs.ref x) key then
    return some (ofBits (← FFI.attrInt (HasAttrs.ref x) key))
  FFI.noteMissing key
  return none
/-- The text stored under `key`; `none` (and reported by `stitch probe`) if missing. -/
def getStr (x : β) (key : String) : IO (Option String) := do
  if ← FFI.attrIsStr (HasAttrs.ref x) key then
    return some (← FFI.attrStr (HasAttrs.ref x) key)
  FFI.noteMissing key
  return none
def hasAttr (x : β) (key : String) : IO Bool := FFI.attrHas (HasAttrs.ref x) key
def delAttr (x : β) (key : String) : IO Unit := FFI.attrDel (HasAttrs.ref x) key
end attrs

namespace Borrow
/-- Replace the stored object. -/
def set {σ : Type} (b : Borrow σ) (v : σ) : IO Unit := b.ref.set v
/-- Change the stored object in place (the stub's `val` is still the value from before). -/
def modify {σ : Type} (b : Borrow σ) (f : σ → σ) : IO Unit := b.ref.modify f
/-- The stored object now (after `set` or `modify`). -/
def get {σ : Type} (b : Borrow σ) : IO σ := b.ref.get
/-- The library took ownership of the object in this call: it leaves the pool. -/
def consume {σ : Type} (b : Borrow σ) : IO Unit := FFI.consume b.ref
end Borrow

instance {σ : Type} [Object σ] : Arg (Borrow σ) where
  spec := .object (Object.name σ) false
  make c i := do
    let r ← FFI.inRef (σ := σ) c.ctx i
    return ⟨← r.get, r⟩

instance {σ : Type} [Object σ] : Arg (Take σ) where
  spec := .object (Object.name σ) true
  make c i := do
    let r ← FFI.inRef (σ := σ) c.ctx i
    return ⟨← r.get, r⟩

/-- Program-wide integers, reset for every program. -/
def globalSet (key : String) (v : Int) : IO Unit := FFI.globalSet key (bits v)
def globalGet (key : String) : IO (Option Int) := do
  if ← FFI.globalHas key then return some (ofBits (← FFI.globalGet key))
  FFI.noteMissing key
  return none

/-! ## Outputs -/

structure OutSpec where
  type : String
  optional : Bool

/-- A type a stub can return. -/
class Ret (ρ : Type) where
  outs : Array OutSpec
  store : Call → ρ → IO Unit

private def storeNew {σ : Type} (c : Call) (k : UInt32) (n : New σ) : IO Unit := do
  FFI.out c.ctx k (← IO.mkRef n.val)

instance : Ret Unit := ⟨#[], fun _ _ => pure ()⟩

instance {σ : Type} [Object σ] : Ret (New σ) where
  outs := #[⟨Object.name σ, false⟩]
  store c n := storeNew c 0 n

instance {σ : Type} [Object σ] : Ret (NewWith σ) where
  outs := #[⟨Object.name σ, false⟩]
  store c n := do
    let r ← IO.mkRef n.val
    for (key, v) in n.ints do FFI.attrSetInt r key (bits v)
    for (key, v) in n.strs do FFI.attrSetStr r key v
    FFI.out c.ctx 0 r

/-- An optional output: `none` for no object. -/
instance {σ : Type} [Object σ] : Ret (Option (New σ)) where
  outs := #[⟨Object.name σ, true⟩]
  store c n := match n with
    | some n => storeNew c 0 n
    | none => pure ()

/-- Two outputs, each optional. -/
instance {σ τ : Type} [Object σ] [Object τ] : Ret (Option (New σ) × Option (New τ)) where
  outs := #[⟨Object.name σ, true⟩, ⟨Object.name τ, true⟩]
  store c n := do
    if let some a := n.1 then storeNew c 0 a
    if let some b := n.2 then storeNew c 1 b

/-! ## Fuzzed parameters -/

private def int (size : UInt32) (signed : Bool) (ctype : String) : ArgSpec :=
  .param 0 size signed 0 0 #[] "" none ctype

instance : Arg UInt8 := ⟨int 1 false "U8", fun c i => return (loadLE (← FFI.raw c.ctx i) 1).toUInt8⟩
instance : Arg UInt16 := ⟨int 2 false "U16", fun c i => return (loadLE (← FFI.raw c.ctx i) 2).toUInt16⟩
instance : Arg UInt32 := ⟨int 4 false "U32", fun c i => return (loadLE (← FFI.raw c.ctx i) 4).toUInt32⟩
instance : Arg UInt64 := ⟨int 8 false "U64", fun c i => return loadLE (← FFI.raw c.ctx i) 8⟩
/-- A signed 64-bit integer. -/
instance : Arg Int := ⟨int 8 true "I64", fun c i => return ofBits (loadLE (← FFI.raw c.ctx i) 8)⟩

instance : Arg Bool where
  spec := .param 2 1 false 0 0 #[] "" none "Bool"
  make c i := do
    let b ← FFI.raw c.ctx i
    return b.size > 0 && (b.get! 0).toNat % 2 == 1

instance : Arg Float where
  spec := .param 1 8 false 0 0 #[] "" none "F64"
  make c i := return FFI.floatOfBits (loadLE (← FFI.raw c.ctx i) 8)

/-- An integer in lo...hi: `Between 0 9`. -/
structure Between (lo hi : Int) where
  val : Int

instance {lo hi : Int} : Arg (Between lo hi) where
  spec := .param 3 8 true lo hi #[] "" none "Range"
  make c i := do
    let v := ofBits (loadLE (← FFI.raw c.ctx i) 8)
    if lo ≤ v && v ≤ hi then return ⟨v⟩
    let span := hi - lo + 1
    let off := (v - lo) % 18446744073709551616
    return ⟨lo + (if span ≤ 0 then 0 else off % span)⟩

/-- An index in 0..<n: `Pick 3`. -/
structure Pick (n : Nat) where
  val : Nat

instance {n : Nat} : Arg (Pick n) where
  spec := .param 4 8 false 0 0 ((Array.range n).map Int.ofNat) "" none "OneOf"
  make c i := do
    let v := (loadLE (← FFI.raw c.ctx i) 8).toNat
    return ⟨if n == 0 then 0 else v % n⟩

/-- Text of at most `max` bytes (UTF-8, invalid bytes replaced): `Str 64`, or `Str 256 KvText`
for a data type. -/
structure Str (max : Nat) (τ : Type := Plain) where
  val : String

instance {max : Nat} {τ : Type} [DataType τ] : Arg (Str max τ) where
  spec := .param 7 (UInt32.ofNat max) false 0 0 #[] (DataType.name τ) (DataType.decoder τ) "Str"
  make c i := return ⟨text (← FFI.decoded c.ctx i (DataType.name τ) (USize.ofNat max))⟩

/-- At most `max` bytes: `Bytes 256`. -/
structure Bytes (max : Nat) (τ : Type := Plain) where
  val : ByteArray

instance {max : Nat} {τ : Type} [DataType τ] : Arg (Bytes max τ) where
  spec := .param 6 (UInt32.ofNat max) false 0 0 #[] (DataType.name τ) (DataType.decoder τ) "Bytes"
  make c i := return ⟨← FFI.decoded c.ctx i (DataType.name τ) (USize.ofNat max)⟩

/-- Path of a temporary file holding at most `max` bytes (valid during the call). -/
structure FilePath (max : Nat) (τ : Type := Plain) where
  path : String

instance {max : Nat} {τ : Type} [DataType τ] : Arg (FilePath max τ) where
  spec := .param 8 (UInt32.ofNat max) false 0 0 #[] (DataType.name τ) (DataType.decoder τ) "File"
  make c i := return ⟨← FFI.file c.ctx i (DataType.name τ) (USize.ofNat max)⟩

/-- A value of data type `τ`, built by its decoder from at most `max` bytes of choices:
`Val Pairs 256`. -/
structure Val (τ : Type) (max : Nat) {α : Type} [Decoded τ α] where
  val : α

instance {τ α : Type} {max : Nat} [Decoded τ α] [Shown α] : Arg (Val τ max) where
  spec := .param 11 (UInt32.ofNat max) false 0 0 #[] (Decoded.name τ)
    (some fun s => return Shown.bytes (← Decoded.decode τ s)) "Val"
  make c i := do
    let s : Source := ⟨← FFI.valueSource c.ctx i (USize.ofNat max)⟩
    try
      return ⟨← Decoded.decode τ s⟩
    finally
      s.free

/-- The recorded choices decoded again (reproducers). -/
def Val.replay {τ α : Type} {max : Nat} [Decoded τ α] (choices : ByteArray) : IO (Val τ max) := do
  let s ← Source.replay choices max
  try
    return ⟨← Decoded.decode τ s⟩
  finally
    s.free

/-- A `Source` for choices made inside the stub (at most `max` bytes of choices): `Choices 256`. -/
structure Choices (max : Nat) where
  source : Source

instance {max : Nat} : Arg (Choices max) where
  spec := .param 10 (UInt32.ofNat max) false 0 0 #[] "" none "Source"
  make c i := return ⟨⟨← FFI.source c.ctx i (USize.ofNat max)⟩⟩

/-! ## Stubs -/

/-- A function that is a stub: arguments that are `Arg`s, ending in `Stub ρ` with `ρ` a `Ret`. -/
class StubFn (φ : Type) where
  specs : Array ArgSpec
  outs : Array OutSpec
  /-- Run it; the numbers are the next object and the next parameter to read. -/
  run : φ → Call → UInt32 → UInt32 → IO (Except Stop Unit)

instance {ρ : Type} [Ret ρ] : StubFn (Stub ρ) where
  specs := #[]
  outs := Ret.outs ρ
  run f c _ _ := do
    match ← f.toBaseIO with
    | .ok r => Ret.store c r; return .ok ()
    | .error e => return .error e

instance {α φ : Type} [Arg α] [StubFn φ] : StubFn (α → φ) where
  specs := #[Arg.spec α] ++ StubFn.specs φ
  outs := StubFn.outs φ
  run f c o p := do
    if (Arg.spec α).isObject then
      StubFn.run (f (← Arg.make c o)) c (o + 1) p
    else
      StubFn.run (f (← Arg.make c p)) c o (p + 1)

/-- A registered stub. -/
structure Endpoint where
  name : String
  file : String
  argNames : Array String
  specs : Array ArgSpec
  outs : Array OutSpec
  run : Call → IO (Except Stop Unit)

initialize endpoints : IO.Ref (Array Endpoint) ← IO.mkRef #[]
initialize starters : IO.Ref (Array (IO Unit)) ← IO.mkRef #[]

/-- Register a stub (the `endpoint` command does). -/
def register {φ : Type} [StubFn φ] (name file : String) (argNames : Array String) (f : φ) : IO Unit :=
  endpoints.modify (·.push {
    name, file, argNames, specs := StubFn.specs φ, outs := StubFn.outs φ,
    run := fun c => StubFn.run f c 0 0 })

/-- Run `f` once per process, before the first program: `initialize Stitch.atStart do ...`
(library-global initialization). -/
def atStart (f : IO Unit) : IO Unit := starters.modify (·.push f)

end Stitch
