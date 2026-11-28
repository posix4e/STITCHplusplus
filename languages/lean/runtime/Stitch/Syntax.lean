/-
The `endpoint` command: a stub and its registration.

    endpoint put (st : Borrow Kv.Store) (key : Str 16) (value : Str 32) : Stub Unit := do
      st.set (← st.val.put key.val value.val)

is the definition `put` plus `initialize Stitch.register "put" ...`, with the stub's name, its
file and its argument names. Without a type the stub is a `Stub Unit`.
-/
import Lean
import Stitch.Basic

namespace Stitch
open Lean

declare_syntax_cat stitchBinderName
syntax ident : stitchBinderName
syntax "_" : stitchBinderName
syntax stitchBinder := "(" stitchBinderName+ " : " term ")"

scoped syntax (name := endpointCmd) (docComment)? "endpoint " ident (ppSpace stitchBinder)* (" : " term)? " := " term : command

macro_rules
  | `($[$doc:docComment]? endpoint $name:ident $bs:stitchBinder* $[: $ty:term]? := $body:term) => do
    let mut names : Array (TSyntax `term) := #[]
    let mut binders : Array (TSyntax ``Lean.Parser.Term.bracketedBinder) := #[]
    for b in bs do
      match b with
      | `(stitchBinder| ($ids:stitchBinderName* : $t:term)) =>
        let mut bi : Array (TSyntax [`ident, ``Lean.Parser.Term.hole]) := #[]
        for id in ids do
          match id with
          | `(stitchBinderName| $x:ident) =>
            names := names.push (quote x.getId.toString)
            bi := bi.push x
          | _ =>
            names := names.push (quote "_")
            bi := bi.push ⟨mkNode ``Lean.Parser.Term.hole #[mkAtom "_"]⟩
        binders := binders.push (← `(bracketedBinder| ($bi* : $t)))
      | _ => Macro.throwUnsupported
    let ty ← match ty with
      | some t => pure t
      | none => `(Stitch.Stub Unit)
    let stub := quote name.getId.toString
    `($[$doc:docComment]? def $name:ident $binders:bracketedBinder* : $ty := $body
      initialize Stitch.register $stub stitch_file% #[$names,*] $name)

end Stitch
