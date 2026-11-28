/-
The C side of the harness API: `glue/stitch_lean.cpp`, on top of the C/C++ runtime
(`languages/cpp/runtime`) through the C interface in `cstitch.h`.

Pointers (a call's context, a `Source`) are `USize`. Objects are `IO.Ref`s; the runtime holds one
reference to each object in the pool and releases it when the object leaves.
-/
namespace Stitch.FFI

@[extern "stitch_lean_setup"] opaque setup (u : Unit) : IO Unit
@[extern "stitch_lean_main"] opaque main (argv : @& Array String) : IO UInt32

-- registration
@[extern "stitch_lean_object"] opaque object (name : @& String) : IO UInt32
/-- The decoder's index, or `0xffffffff` without one. -/
@[extern "stitch_lean_datatype"] opaque datatype (name : @& String) (hasDecoder : UInt8) : IO UInt32
@[extern "stitch_lean_ep_begin"] opaque epBegin (name file : @& String) : IO Unit
@[extern "stitch_lean_ep_object"] opaque epObject (argName : @& String) (type : UInt32) (take : UInt8) : IO Unit
@[extern "stitch_lean_ep_param"] opaque epParam (argName : @& String) (kind size : UInt32) (isSigned : UInt8)
    (lo hi : UInt64) (values : @& ByteArray) (datatype ctype : @& String) : IO Unit
@[extern "stitch_lean_ep_out"] opaque epOut (type : UInt32) (optional : UInt8) : IO Unit
@[extern "stitch_lean_ep_end"] opaque epEnd (u : Unit) : IO UInt32

-- during a call
@[extern "stitch_lean_in"] opaque inRef {σ : Type} (ctx : USize) (k : UInt32) : IO (IO.Ref σ)
@[extern "stitch_lean_raw"] opaque raw (ctx : USize) (k : UInt32) : IO ByteArray
@[extern "stitch_lean_decoded"] opaque decoded (ctx : USize) (k : UInt32) (datatype : @& String) (max : USize) : IO ByteArray
@[extern "stitch_lean_file"] opaque file (ctx : USize) (k : UInt32) (datatype : @& String) (max : USize) : IO String
@[extern "stitch_lean_source"] opaque source (ctx : USize) (k : UInt32) (max : USize) : IO USize
@[extern "stitch_lean_value_source"] opaque valueSource (ctx : USize) (k : UInt32) (max : USize) : IO USize
@[extern "stitch_lean_out"] opaque out {σ : Type} (ctx : USize) (k : UInt32) (ref : IO.Ref σ) : IO Unit
@[extern "stitch_lean_consume"] opaque consume {σ : Type} (ref : @& IO.Ref σ) : IO Unit
@[extern "stitch_lean_reason"] opaque reason (s : @& String) : IO Unit
@[extern "stitch_lean_log"] opaque log (s : @& String) : IO Unit
@[extern "stitch_lean_tracing"] opaque tracing (u : Unit) : IO Bool
@[extern "stitch_lean_use"] opaque use {α : Type} (a : @& α) : IO Unit
/-- The float with these IEEE 754 bits (`Float.ofBits`, which older toolchains lack). -/
@[extern "stitch_lean_float_of_bits"] opaque floatOfBits (bits : UInt64) : Float

-- attributes and globals (integers travel as their 64-bit two's complement)
@[extern "stitch_lean_repro_mode"] opaque reproMode (u : Unit) : IO Unit
@[extern "stitch_lean_attr_set_int"] opaque attrSetInt {σ : Type} (ref : @& IO.Ref σ) (key : @& String) (v : UInt64) : IO Unit
@[extern "stitch_lean_attr_set_str"] opaque attrSetStr {σ : Type} (ref : @& IO.Ref σ) (key v : @& String) : IO Unit
@[extern "stitch_lean_attr_has"] opaque attrHas {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO Bool
@[extern "stitch_lean_attr_int"] opaque attrInt {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO UInt64
@[extern "stitch_lean_attr_is_int"] opaque attrIsInt {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO Bool
@[extern "stitch_lean_attr_str"] opaque attrStr {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO String
@[extern "stitch_lean_attr_is_str"] opaque attrIsStr {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO Bool
@[extern "stitch_lean_attr_del"] opaque attrDel {σ : Type} (ref : @& IO.Ref σ) (key : @& String) : IO Unit
@[extern "stitch_lean_global_set"] opaque globalSet (key : @& String) (v : UInt64) : IO Unit
@[extern "stitch_lean_global_has"] opaque globalHas (key : @& String) : IO Bool
@[extern "stitch_lean_global_get"] opaque globalGet (key : @& String) : IO UInt64
@[extern "stitch_lean_note_missing"] opaque noteMissing (key : @& String) : IO Unit

-- Source
@[extern "stitch_lean_src_uint"] opaque srcUInt (s : USize) (bytes : UInt32) : IO UInt64
@[extern "stitch_lean_src_range"] opaque srcRange (s : USize) (lo hi : UInt64) : IO UInt64
@[extern "stitch_lean_src_coin"] opaque srcCoin (s : USize) (p : Float) : IO Bool
@[extern "stitch_lean_src_more"] opaque srcMore (s : USize) (site : UInt32) : IO Bool
@[extern "stitch_lean_src_bytes"] opaque srcBytes (s : USize) (max : USize) : IO ByteArray
@[extern "stitch_lean_src_str"] opaque srcStr (s : USize) (max : USize) : IO ByteArray
@[extern "stitch_lean_src_token"] opaque srcToken (s : USize) : IO ByteArray
@[extern "stitch_lean_src_f64"] opaque srcF64 (s : USize) : IO Float
@[extern "stitch_lean_src_f64_in"] opaque srcF64In (s : USize) (lo hi : Float) : IO Float
@[extern "stitch_lean_src_fixed"] opaque srcFixed (s : USize) (n : USize) : IO ByteArray
@[extern "stitch_lean_src_rest"] opaque srcRest (s : USize) : IO ByteArray
@[extern "stitch_lean_src_position"] opaque srcPosition (s : USize) : IO USize
@[extern "stitch_lean_src_remaining"] opaque srcRemaining (s : USize) : IO USize
@[extern "stitch_lean_src_exhausted"] opaque srcExhausted (s : USize) : IO Bool
@[extern "stitch_lean_source_new"] opaque sourceNew (bytes : @& ByteArray) (cap : USize) : IO USize
@[extern "stitch_lean_source_free"] opaque sourceFree (s : USize) : IO Unit
@[extern "stitch_lean_append"] opaque append (out : USize) (bytes : @& ByteArray) : IO Unit

end Stitch.FFI
