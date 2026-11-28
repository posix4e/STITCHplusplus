/-! A tiny key-value store with planted bugs (STITCH++ example). -/

namespace Kv

structure Store where
  /-- The entries, newest value of each key. -/
  entries : Array (String × String) := #[]
  /-- The keys in insertion order. -/
  order : Array String := #[]

namespace Store

def get? (st : Store) (key : String) : Option String :=
  (st.entries.find? (·.1 == key)).map (·.2)

def put (st : Store) (key value : String) : Except String Store :=
  if key.isEmpty || key.contains '\n' || value.contains '\n' then
    .error "keys and values are single non-empty lines"
  else if (st.get? key).isSome then
    .ok { st with entries := st.entries.map fun (k, v) => if k == key then (k, value) else (k, v) }
  else
    .ok { entries := st.entries.push (key, value), order := st.order.push key }

def remove (st : Store) (key : String) : Store :=
  if (st.get? key).isNone then st
  else
    { entries := st.entries.filter (·.1 != key)
      -- BUG: temporary keys stay in the order list
      order := if key.startsWith "tmp" then st.order else st.order.filter (· != key) }

/-- The entries in insertion order. -/
def items (st : Store) : Array (String × String) :=
  st.order.map fun k => (k, (st.get? k).get!)   -- `get!` of `none` after removing a tmp key

/-- Puts every entry of `other` into this store. -/
def merge (st other : Store) : Except String Store :=
  other.items.foldlM (fun acc (k, v) => acc.put k v) st

def dump (st : Store) : String :=
  "\n".intercalate (st.items.map fun (k, v) => s!"{k}={v}").toList

def byteAt (st : Store) (key : String) (i : Nat) : Option UInt8 :=
  match st.get? key with
  | none => none
  | some v =>
    let b := v.toUTF8
    if i ≤ b.size then some b[i]! else none   -- BUG: off by one, index out of bounds

end Store

def load (text : String) : Except String Store := do
  let mut st : Store := {}
  for line in text.splitOn "\n" do
    if line.isEmpty then continue
    match line.splitOn "=" with
    | [_] => throw "line without '='"
    | k :: rest =>
      let mut v := rest.head!   -- BUG: values containing '=' do not round-trip
      if v.startsWith "#!" then
        v := ((toString (v.drop 2)).splitOn " ")[1]!   -- BUG: index out of bounds on "#!x"
      st ← st.put k v
    | [] => pure ()
  return st

end Kv
