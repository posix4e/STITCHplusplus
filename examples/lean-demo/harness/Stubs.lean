import Stitch
import Kv
open Stitch

instance : Object Kv.Store := ⟨"Store"⟩

structure KvText
instance : Decoded KvText String where
  name := "KvText"
  decode s := do
    let mut lines : Array String := #[]
    while ← s.more do
      let key ← if ← s.coin 0.3 then s.token else s.str 8
      lines := lines.push s!"{key}={← s.str 12}"
    return "\n".intercalate lines.toList

endpoint new_store : Stub (New Kv.Store) :=
  return ⟨{}⟩

endpoint load (text : Str 256 KvText) : Stub (New Kv.Store) := do
  return ⟨← Kv.load text.val⟩

endpoint put (st : Borrow Kv.Store) (key : Str 16) (value : Str 32) := do
  st.set (← st.val.put key.val value.val)

endpoint remove (st : Borrow Kv.Store) (key : Str 16) := do
  st.set (st.val.remove key.val)

endpoint byte_at (st : Borrow Kv.Store) (key : Str 16) (i : Between 0 64) := do
  use (st.val.byteAt key.val i.val.toNat)

endpoint roundtrip (st : Borrow Kv.Store) := do
  let again ← Kv.load st.val.dump
  check (again.items == st.val.items) "dump/load roundtrip"

-- A typed data type: Pairs decodes to an array of (key, value), drawing each with Pair's decoder.
structure Pair
instance : Decoded Pair (String × String) where
  name := "Pair"
  decode s := do
    let key ← if ← s.coin 0.3 then s.token else s.str 8
    let value ← if ← s.coin then s.str 12 else pure (toString ((← s.f64In 0 100) * 100).floor)
    return (key, value)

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
