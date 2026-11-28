/-
Reproducers written by `stitch write`: a `main` for the harness package that calls the stubs
directly (no engine, no program interpreter).

    def main : IO UInt32 := reproMain do
      let store0 ← obj (← call 0 "new_store" new_store)
      callBails 1 "put" (put (← store0.borrow) ⟨"k"⟩ ⟨"v"⟩)

A call that succeeded in the original run but bails now is a divergence (exit 99). Panics and
sanitizer reports end the process as in the fuzzer; a failed check prints its report.
-/
import Stitch.Basic

namespace Stitch

/-- Why a reproducer stopped. -/
inductive ReproStop where
  | diverged (why : String)
  | failed (what : String)

/-- The monad of a reproducer's program: `IO`, plus stopping (see `Stub` for why it is an `EIO`). -/
abbrev Repro := EIO ReproStop

instance : MonadLift IO Repro := ⟨fun act => act.toEIO fun e => .diverged s!"threw: {e}"⟩

initialize reproNode : IO.Ref (Nat × String) ← IO.mkRef (0, "?")

private def reproTrace : IO Bool := return (← IO.getEnv "STITCH_REPRO_TRACE").isSome

/-- A call that succeeded in the original run. -/
def call {ρ : Type} (n : Nat) (name : String) (f : Stub ρ) : Repro ρ := do
  reproNode.set (n, name)
  match ← f.toBaseIO with
  | .ok v =>
    if ← reproTrace then IO.eprintln s!"[repro] #{n} {name} -> ok"
    return v
  | .error (.bail reason) =>
    throw (.diverged s!"bailed: \"{reason}\" (it succeeded in the original run)")
  | .error (.failed what) => throw (.failed what)
  | .error (.io e) => throw (.diverged s!"threw: {e} (it succeeded in the original run)")

/-- A call that bailed in the original run. -/
def callBails {ρ : Type} (n : Nat) (name : String) (f : Stub ρ) : Repro Unit := do
  reproNode.set (n, name)
  match ← f.toBaseIO with
  | .error (.failed what) => throw (.failed what)
  | _ => if ← reproTrace then IO.eprintln s!"[repro] #{n} {name} -> bail"

/-- Run the program; report a failed check in the fuzzer's format (exit 1), a divergence (exit 99). -/
def reproMain (program : Repro Unit) : IO UInt32 := do
  FFI.reproMode ()
  for f in ← starters.get do f
  match ← program.toBaseIO with
  | .ok () => return 0
  | .error (.failed what) =>
    IO.eprintln s!"\n[stitch] CHECK FAILED: {what} (node {(← reproNode.get).1})"
    return 1
  | .error (.diverged why) =>
    let (n, name) ← reproNode.get
    IO.eprintln s!"\n[repro] DIVERGED at call #{n} {name}: {why}"
    return 99

/-- An object a reproducer's call produced. -/
structure Kept (σ : Type) where
  ref : IO.Ref σ

/-- A stub result that holds an object: `New σ`, `NewWith σ`, `Option (New σ)`. -/
class Keeps (ρ : Type) (σ : outParam Type) where
  keep : ρ → Repro (Kept σ)

instance {σ : Type} : Keeps (New σ) σ where
  keep n := return ⟨← IO.mkRef n.val⟩

instance {σ : Type} : Keeps (NewWith σ) σ where
  keep n := do
    let r ← IO.mkRef n.val
    for (key, v) in n.ints do FFI.attrSetInt r key (bits v)
    for (key, v) in n.strs do FFI.attrSetStr r key v
    return ⟨r⟩

instance {σ : Type} : Keeps (Option (New σ)) σ where
  keep
    | some n => return ⟨← IO.mkRef n.val⟩
    | none => throw (.diverged "produced no object (it produced one in the original run)")

/-- The output of a call that produced it in the original run (optional outputs too). -/
def obj {ρ σ : Type} [Keeps ρ σ] (r : ρ) : Repro (Kept σ) := Keeps.keep r

namespace Kept
/-- This object as an input. -/
def borrow {σ : Type} (k : Kept σ) : IO (Borrow σ) := return ⟨← k.ref.get, k.ref⟩
def take {σ : Type} (k : Kept σ) : IO (Take σ) := return ⟨← k.ref.get, k.ref⟩
end Kept

/-- A temporary file holding `bytes` (reproducers). -/
def FilePath.ofBytes {max : Nat} {τ : Type} (bytes : ByteArray) : IO (FilePath max τ) := do
  let path := s!"/tmp/stitch-repro-{← IO.monoNanosNow}-{← IO.rand 0 1000000000}"
  IO.FS.writeBinFile path bytes
  return ⟨path⟩

/-- A `Choices` argument that replays recorded choices (reproducers). -/
def Choices.replay {max : Nat} (choices : ByteArray) : IO (Choices max) :=
  return ⟨← Source.replay choices max⟩

end Stitch
