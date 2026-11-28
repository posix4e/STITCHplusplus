/-
`stitch_site%`: a number for the place it is written (file and position), and `stitch_file%`:
the file's name.
-/
import Lean

namespace Stitch
open Lean Elab Term

/-- A 32-bit hash of this file's name and the position of the enclosing call. -/
elab "stitch_site%" : term => do
  let pos := ((← getRef).getPos?.getD 0).byteIdx
  let h := mixHash (hash (← getFileName)) (hash pos)
  return mkApp (mkConst ``UInt32.ofNat) (mkNatLit (h.toNat % 4294967296))

/-- The name of the file being compiled. -/
elab "stitch_file%" : term => do
  return mkStrLit (← getFileName)

end Stitch
