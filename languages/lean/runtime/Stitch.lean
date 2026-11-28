/-
STITCH++ harness API for Lean.

    import Stitch
    import Kv
    open Stitch

    instance : Object Kv.Store := ⟨"Store"⟩

    endpoint load (text : Str 256) : Stub (New Kv.Store) := do
      return ⟨← Kv.load text.val⟩                      -- an `Except` error is a bail

    endpoint put (st : Borrow Kv.Store) (key : Str 16) (value : Str 32) := do
      st.set (← st.val.put key.val value.val)

`Borrow σ` uses an object, `Take σ` consumes it, a returned `New σ` produces one. Other arguments
are fuzzed. Bugs are panics (`arr[i]!`, `panic!`, `unreachable!`, `get!`), failed checks, sanitizer
reports in C code and programs that run past the time limit.
Reference: `stitch guide lean`.
-/
import Stitch.FFI
import Stitch.Basic
import Stitch.Syntax
import Stitch.Run
import Stitch.Standalone
