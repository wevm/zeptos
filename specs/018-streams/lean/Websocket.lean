/-
A WebSocket reader returns the frames that the peer wrote, however the network cuts them. The fuzz
test of `src/core/websocket.zig` compares three chunks with a whole input of at most 2,048 bytes.
This file proves the claim for every input, every division and every buffer, in core Lean with no
library.

`parse` is `Reader.takeFrame`, `onFrame` is `Reader.read`, and `feed` is the host's loop over `push`
and `next`. `decode_encode` proves that a frame survives the wire. `feed_whole` proves that
chunks do not matter and that a full buffer never stalls the loop. `fragments_join` proves that a
fragmented message arrives whole. `tests/labs/websocket_model_lab.zig` compares the reader here
with the Zig code.

A byte is a natural number below 256, which `decode_encode` assumes only of the header.
-/

abbrev Bytes := List Nat

inductive Err where
  | InvalidOpcode | MessageTooLong | UnmaskedFrameFromClient | ReceivedAfterClosing
  | NonZeroReservedBits | MaskedFrameFromServer | FragmentedControlFrame | ControlFrameTooBig
  | InvalidCloseSequence | UnexpectedContinueFrame | ExpectedFragment | InvalidUtf8
  deriving DecidableEq, Repr

structure Frame where
  fin : Bool
  rsv : Nat := 0
  opcode : Nat
  /-- The key of a masked frame, which a client sends. -/
  key : Option (Nat × Nat × Nat × Nat)
  payload : Bytes
  deriving DecidableEq

/-! ## One frame -/

/-- XORs the bytes with the key, which repeats. -/
def mask : Nat × Nat × Nat × Nat → Bytes → Bytes
  | _, [] => []
  | (a, b, c, d), x :: xs => (x ^^^ a) :: mask (b, c, d, a) xs

theorem mask_length (key : Nat × Nat × Nat × Nat) (xs : Bytes) :
    (mask key xs).length = xs.length := by
  induction xs generalizing key with
  | nil => rfl
  | cons x xs ih => obtain ⟨a, b, c, d⟩ := key; simp [mask, ih]

/-- Masking twice restores the payload. -/
theorem mask_mask (key : Nat × Nat × Nat × Nat) (xs : Bytes) : mask key (mask key xs) = xs := by
  induction xs generalizing key with
  | nil => rfl
  | cons x xs ih =>
    obtain ⟨a, b, c, d⟩ := key
    simp [mask, ih, Nat.xor_assoc]

def big (bs : Bytes) : Nat := bs.foldl (fun n b => n * 256 + b) 0

def known (opcode : Nat) : Bool := opcode ≤ 2 || (8 ≤ opcode && opcode ≤ 10)

/-- The bytes of a header after its first two, from its second byte. -/
def extra (b1 : Nat) : Nat :=
  (if b1 % 128 = 126 then 2 else if b1 % 128 = 127 then 8 else 0) + if 128 ≤ b1 then 4 else 0

/-- The payload's length and the mask key, from the second byte and the rest of the header. -/
def lengthOf (b1 : Nat) (head : Bytes) : Nat :=
  if b1 % 128 = 126 then big (head.take 2)
  else if b1 % 128 = 127 then big (head.take 8)
  else b1 % 128

def keyOf (b1 : Nat) (head : Bytes) : Option (Nat × Nat × Nat × Nat) :=
  if 128 ≤ b1 then
    match head.drop (head.length - 4) with
    | [a, b, c, d] => some (a, b, c, d)
    | _ => none
  else none

/-- What a whole header and payload mean, once both are in the buffer. -/
def frameOf (server : Bool) (b0 b1 : Nat) (head payload : Bytes) : Except Err Frame :=
  let key := keyOf b1 head
  if server && key.isNone then .error .UnmaskedFrameFromClient
  else .ok {
    fin := decide (128 ≤ b0), rsv := b0 / 16 % 8, opcode := b0 % 16, key
    payload := match server, key with
      | true, some k => mask k payload
      | _, _ => payload }

/-- One frame from the unread input, with a window of `w` bytes: the buffer less the fragments it
holds. Nothing when more input is needed. -/
def parse (server : Bool) (w : Nat) : Bytes → Except Err (Option (Frame × Bytes))
  | b0 :: b1 :: t =>
    if w < 2 + extra b1 then .error .MessageTooLong
    else if t.length < extra b1 then .ok none
    else if known (b0 % 16) = false then .error .InvalidOpcode
    else
      let head := t.take (extra b1)
      let len := lengthOf b1 head
      let body := t.drop (extra b1)
      if w - (2 + extra b1) < len then .error .MessageTooLong
      else if body.length < len then .ok none
      else
        match frameOf server b0 b1 head (body.take len) with
        | .error e => .error e
        | .ok frame => .ok (some (frame, body.drop len))
  | _ => .ok none

theorem parse_shorter (server : Bool) (w : Nat) (bs rest : Bytes) (f : Frame)
    (h : parse server w bs = .ok (some (f, rest))) : rest.length + 2 ≤ bs.length := by
  unfold parse at h
  split at h
  · next b0 b1 t =>
    simp only at h
    (repeat' split at h) <;> simp at h
    obtain ⟨_, rfl⟩ := h
    simp only [List.length_drop, List.length_cons]; omega
  · simp at h

/-- A decision stands whatever bytes follow. -/
theorem parse_append (server : Bool) (w : Nat) (bs x : Bytes) :
    match parse server w bs with
    | .error e => parse server w (bs ++ x) = .error e
    | .ok none => True
    | .ok (some (f, rest)) => parse server w (bs ++ x) = .ok (some (f, rest ++ x)) := by
  match bs with
  | [] | [_] => simp [parse]
  | b0 :: b1 :: t =>
    simp only [parse, List.cons_append]
    by_cases h1 : w < 2 + extra b1
    · simp [h1]
    · by_cases h2 : t.length < extra b1
      · simp [h1, h2]
      · have e1 : ¬ (t ++ x).length < extra b1 := by simp; omega
        have e2 : (t ++ x).take (extra b1) = t.take (extra b1) :=
          List.take_append_of_le_length (by omega)
        have e3 : (t ++ x).drop (extra b1) = t.drop (extra b1) ++ x :=
          List.drop_append_of_le_length (by omega)
        by_cases h3 : known (b0 % 16) = false
        · simp only [h1, h2, e1, h3, ite_true, ite_false]
        · have h3' : known (b0 % 16) = true := by simpa using h3
          simp only [h1, h2, h3', e1, e2, e3, ite_false, Bool.true_eq_false]
          generalize t.take (extra b1) = head
          generalize t.drop (extra b1) = body
          by_cases h4 : w - (2 + extra b1) < lengthOf b1 head
          · simp only [h4, ite_true]
          · by_cases h5 : body.length < lengthOf b1 head
            · simp only [h4, h5, ite_false, ite_true]
            · have e4 : ¬ (body ++ x).length < lengthOf b1 head := by
                simp only [List.length_append]; omega
              simp only [h4, h5, e4, ite_false]
              rw [List.take_append_of_le_length (by omega),
                List.drop_append_of_le_length (by omega)]
              cases frameOf server b0 b1 head (body.take (lengthOf b1 head)) <;> rfl

/-- S6: input that fills the window always decides a frame, so a full buffer never waits. -/
theorem full_decides (server : Bool) (w : Nat) (bs : Bytes) (hw : 2 ≤ w) (full : w ≤ bs.length) :
    parse server w bs ≠ .ok none := by
  match bs with
  | [] | [_] => simp at full; omega
  | b0 :: b1 :: t =>
    simp only [parse]
    simp only [List.length_cons] at full
    split
    · simp
    · split
      · omega
      · split
        · simp
        · split
          · simp
          · split
            · next h => simp only [List.length_drop] at h; omega
            · split <;> simp

/-! ## The wire form of a frame -/

/-- `n` as `count` bytes, the most significant first. -/
def bytesOf : Nat → Nat → Bytes
  | 0, _ => []
  | count + 1, n => bytesOf count (n / 256) ++ [n % 256]

theorem bytesOf_length (count n : Nat) : (bytesOf count n).length = count := by
  induction count generalizing n with
  | zero => rfl
  | succ count ih => simp [bytesOf, ih]

theorem big_bytesOf (count n : Nat) (h : n < 256 ^ count) : big (bytesOf count n) = n := by
  induction count generalizing n with
  | zero => simp at h; subst h; rfl
  | succ count ih =>
    have : n / 256 < 256 ^ count := by
      rw [Nat.div_lt_iff_lt_mul (by omega)]; rwa [Nat.pow_succ] at h
    simp only [bytesOf, big, List.foldl_append, List.foldl_cons, List.foldl_nil]
    have := ih _ this
    simp only [big] at this
    rw [this]; omega

def keyBytes : Option (Nat × Nat × Nat × Nat) → Bytes
  | some (a, b, c, d) => [a, b, c, d]
  | none => []

def masked : Option (Nat × Nat × Nat × Nat) → Bytes → Bytes
  | some k, payload => mask k payload
  | none, payload => payload

theorem masked_length (key : Option (Nat × Nat × Nat × Nat)) (xs : Bytes) :
    (masked key xs).length = xs.length := by
  cases key <;> simp [masked, mask_length]

/-- The second byte of the header, where `bit` is 128 for a masked frame, and the extended
length. -/
def writeLength (bit n : Nat) : Nat × Bytes :=
  if n < 126 then (bit + n, [])
  else if n < 65536 then (bit + 126, bytesOf 2 n)
  else (bit + 127, bytesOf 8 n)

def maskBit (key : Option (Nat × Nat × Nat × Nat)) : Nat := if key.isSome then 128 else 0

/-- `header`, then the payload, masked when the frame has a key. -/
def encode (f : Frame) : Bytes :=
  let (b1, ext) := writeLength (maskBit f.key) f.payload.length
  ((if f.fin then 128 else 0) + f.opcode) :: b1 ::
    (ext ++ keyBytes f.key ++ masked f.key f.payload)

/-- The most bytes of a payload whose length a header can hold, and one more: 2^64. -/
def lengths : Nat := 256 ^ 8

theorem writeLength_reads (bit n : Nat) (tail : Bytes) (hb : bit = 0 ∨ bit = 128)
    (hn : n < lengths) :
    lengthOf (writeLength bit n).1 ((writeLength bit n).2 ++ tail) = n ∧
    extra (writeLength bit n).1 = (writeLength bit n).2.length + bit / 32 ∧
    extra (writeLength bit n).1 ≤ 12 ∧
    decide (128 ≤ (writeLength bit n).1) = decide (bit = 128) := by
  unfold writeLength
  by_cases h1 : n < 126
  · simp only [h1, ite_true]
    have e : (bit + n) % 128 = n := by omega
    have n1 : n ≠ 126 := by omega
    have n2 : n ≠ 127 := by omega
    refine ⟨by simp only [lengthOf, e, n1, n2, ite_false], ?_, ?_, ?_⟩
    · simp only [extra, e, n1, n2, ite_false, List.length_nil]
      rcases hb with rfl | rfl <;> split <;> omega
    · simp only [extra, e, n1, n2, ite_false]; split <;> omega
    · rcases hb with rfl | rfl <;> simp <;> omega
  · by_cases h2 : n < 65536
    · simp only [h1, h2, ite_true, ite_false]
      have t : (bytesOf 2 n ++ tail).take 2 = bytesOf 2 n := List.take_left' (bytesOf_length 2 _)
      have v : big (bytesOf 2 n) = n := big_bytesOf 2 n (by omega)
      rcases hb with rfl | rfl <;> simp [lengthOf, extra, t, v, bytesOf_length]
    · simp only [h1, h2, ite_false]
      have t : (bytesOf 8 n ++ tail).take 8 = bytesOf 8 n := List.take_left' (bytesOf_length 8 _)
      have v : big (bytesOf 8 n) = n := big_bytesOf 8 n hn
      rcases hb with rfl | rfl <;> simp [lengthOf, extra, t, v, bytesOf_length]

/-- The frames that `header` writes: a known opcode, no reserved bit, a length of 64 bits, and a
key exactly when a client writes. -/
structure Frame.Writable (f : Frame) (server : Bool) : Prop where
  opcode : known f.opcode = true
  rsv : f.rsv = 0
  len : f.payload.length < lengths
  key : f.key.isSome = server

theorem known_small (op : Nat) (h : known op = true) : op < 16 := by
  simp [known] at h; omega

/-- S4: a frame that the writer encoded decodes to itself, and the bytes after it stay. -/
theorem decode_encode (server : Bool) (w : Nat) (f : Frame) (rest : Bytes)
    (ok : f.Writable server) (fits : f.payload.length + 14 ≤ w) :
    parse server w (encode f ++ rest) = .ok (some (f, rest)) := by
  obtain ⟨fin, rsv, op, key, payload⟩ := f
  obtain ⟨hop, hrsv, hlen, hkey⟩ := ok
  simp only at hop hrsv hlen hkey fits
  subst hrsv
  have small := known_small op hop
  have hbit : maskBit key = 0 ∨ maskBit key = 128 := by unfold maskBit; split <;> simp
  obtain ⟨l1, l2, l3, l4⟩ := writeLength_reads (maskBit key) payload.length (keyBytes key) hbit hlen
  unfold encode
  simp only
  generalize (writeLength (maskBit key) payload.length).1 = b1 at *
  generalize (writeLength (maskBit key) payload.length).2 = ext at *
  have headLen : (ext ++ keyBytes key).length = extra b1 := by
    rw [l2]; cases key <;> simp [keyBytes, maskBit]
  have keyed : keyOf b1 (ext ++ keyBytes key) = key := by
    unfold keyOf
    cases key with
    | none => simp [maskBit] at l4; simp [Nat.not_le.mpr l4]
    | some k => obtain ⟨a, b, c, d⟩ := k; simp [maskBit] at l4; simp [l4, keyBytes]
  have b0op : ((if fin then 128 else 0) + op) % 16 = op := by split <;> omega
  have b0fin : decide (128 ≤ (if fin then 128 else 0) + op) = fin := by
    cases fin <;> simp <;> omega
  have b0rsv : ((if fin then 128 else 0) + op) / 16 % 8 = 0 := by split <;> omega
  have bodyLen := masked_length key payload
  simp only [List.cons_append, List.append_assoc]
  rw [← List.append_assoc ext]
  simp only [parse]
  rw [List.take_left' headLen, List.drop_left' headLen, l1, b0op]
  have n1 : ¬ w < 2 + extra b1 := by omega
  have n2 : ¬ (ext ++ keyBytes key ++ (masked key payload ++ rest)).length < extra b1 := by
    rw [List.length_append, headLen]; omega
  have n3 : ¬ w - (2 + extra b1) < payload.length := by omega
  have n4 : ¬ (masked key payload ++ rest).length < payload.length := by
    rw [List.length_append, bodyLen]; omega
  simp only [n1, n2, n3, n4, hop, ite_false, Bool.true_eq_false]
  rw [List.take_left' bodyLen, List.drop_left' bodyLen]
  unfold frameOf
  simp only [keyed, b0op, b0fin, b0rsv]
  cases key with
  | none => simp at hkey; subst hkey; simp [masked]
  | some k => simp at hkey; subst hkey; simp [masked, mask_mask]

/-! ## UTF-8, one byte at a time -/

/-- The ranges that the rest of a sequence must fall in, and none between sequences. -/
abbrev Utf := List (Nat × Nat)

def tail : Nat × Nat := (128, 191)

/-- Unicode Table 3-7: the second byte's range depends on the first. -/
def utfStep : Utf → Nat → Option Utf
  | (lo, hi) :: rest, b => if lo ≤ b ∧ b ≤ hi then some rest else none
  | [], b =>
    if b < 128 then some []
    else if 194 ≤ b ∧ b ≤ 223 then some [tail]
    else if b = 224 then some [(160, 191), tail]
    else if b = 237 then some [(128, 159), tail]
    else if 225 ≤ b ∧ b ≤ 239 then some [tail, tail]
    else if b = 240 then some [(144, 191), tail, tail]
    else if 241 ≤ b ∧ b ≤ 243 then some [tail, tail, tail]
    else if b = 244 then some [(128, 143), tail, tail]
    else none

/-- The state after `bs`, or nothing at the first byte that no valid text holds. `validPrefix`. -/
def utf : Utf → Bytes → Option Utf
  | st, [] => some st
  | st, b :: bs => (utfStep st b).bind (utf · bs)

def valid (bs : Bytes) : Bool := utf [] bs = some []

theorem utf_append (a b : Bytes) (st : Utf) : utf st (a ++ b) = (utf st a).bind (utf · b) := by
  induction a generalizing st with
  | nil => rfl
  | cons x a ih => simp [utf, Option.bind_assoc, ih]

/-! ## Messages -/

inductive Conn where
  | active | closedByUs | closedByPeer | acknowledged
  deriving DecidableEq

inductive Out where
  | text (payload : Bytes)
  | binary (payload : Bytes)
  | ping (payload : Bytes)
  | pong (payload : Bytes)
  | close (sent : Option (Nat × Bytes))
  /-- The frame that the host writes before it reads again. -/
  | reply (opcode : Nat) (payload : Bytes)
  | fail (error : Err)
  deriving DecidableEq

/-- An unfinished message: whether it is text, its bytes, and where its last sequence stands. -/
structure Open where
  text : Bool
  payload : Bytes
  utf : Utf := []

structure Reader where
  server : Bool
  /-- The buffer's size. -/
  cap : Nat
  conn : Conn := .active
  message : Option Open := none
  dead : Bool := false

/-- The bytes of the unfinished message. -/
def Reader.held (r : Reader) : Nat := (r.message.map (·.payload.length)).getD 0

/-- The buffer less the unfinished message. -/
def Reader.window (r : Reader) : Nat := r.cap - r.held

def Reader.failed (r : Reader) (e : Err) : List Out × Reader := ([.fail e], { r with dead := true })

def allowed (code : Nat) : Bool :=
  (1000 ≤ code && code ≤ 1004) || (1007 ≤ code && code ≤ 1014) || (3000 ≤ code && code ≤ 4999)

def violation : Bytes := "Protocol violation".toList.map Char.toNat

def closePayload : Option (Nat × Bytes) → Bytes
  | none => []
  | some (code, reason) => code / 256 :: code % 256 :: reason

def readClose (r : Reader) (payload : Bytes) : List Out × Reader :=
  let go (sent : Option (Nat × Bytes)) : List Out × Reader :=
    if r.conn = .closedByUs then ([.close sent], { r with conn := .acknowledged })
    else
      let echo := sent.map fun (code, reason) =>
        if allowed code then (code, reason) else (1002, violation)
      ([.close echo, .reply 8 (closePayload echo)], { r with conn := .closedByPeer })
  match payload with
  | [] => go none
  | [_] => r.failed .InvalidCloseSequence
  | a :: b :: reason =>
    if valid reason then go (some (a * 256 + b, reason)) else r.failed .InvalidUtf8

/-- Adds a fragment to the message, and ends the message at the final one. `extend`. -/
def readFragment (r : Reader) (m : Open) (f : Frame) : List Out × Reader :=
  let payload := m.payload ++ f.payload
  match (if m.text then utf m.utf f.payload else some []) with
  | none => r.failed .InvalidUtf8
  | some st =>
    if f.fin = false then ([], { r with message := some { text := m.text, payload, utf := st } })
    else if st ≠ [] then r.failed .InvalidUtf8
    else ([if m.text then .text payload else .binary payload], { r with message := none })

/-- The checks on a whole frame, in the order of `Reader.read`. -/
def onFrame (r : Reader) (f : Frame) : List Out × Reader :=
  if r.conn = .closedByPeer ∨ r.conn = .acknowledged then r.failed .ReceivedAfterClosing
  else if f.rsv ≠ 0 then r.failed .NonZeroReservedBits
  else if r.server = false ∧ f.key.isSome then r.failed .MaskedFrameFromServer
  else if 8 ≤ f.opcode then
    if f.fin = false then r.failed .FragmentedControlFrame
    else if 125 < f.payload.length then r.failed .ControlFrameTooBig
    else if f.opcode = 9 then
      (.ping f.payload :: (if r.conn = .active then [.reply 10 f.payload] else []), r)
    else if f.opcode = 10 then ([.pong f.payload], r)
    else readClose r f.payload
  else
    match r.message with
    | some m => if f.opcode = 0 then readFragment r m f else r.failed .ExpectedFragment
    | none =>
      if f.opcode = 0 then r.failed .UnexpectedContinueFrame
      else readFragment r { text := f.opcode = 1, payload := [] } f

/-- `next`, repeated until it returns nothing. -/
def drain (r : Reader) (buf : Bytes) : List Out × Reader × Bytes :=
  if r.dead then ([], r, buf)
  else match _h : parse r.server r.window buf with
    | .error e => ((r.failed e).1, (r.failed e).2, buf)
    | .ok none => ([], r, buf)
    | .ok (some (f, rest)) =>
      let next := drain (onFrame r f).2 rest
      ((onFrame r f).1 ++ next.1, next.2)
termination_by buf.length
decreasing_by have := parse_shorter _ _ _ _ _ _h; omega

theorem drain_dead (r : Reader) (buf : Bytes) (h : r.dead = true) :
    drain r buf = ([], r, buf) := by
  rw [drain]; simp [h]

theorem drain_error (r : Reader) (buf : Bytes) (e : Err) (h : r.dead = false)
    (hp : parse r.server r.window buf = .error e) :
    drain r buf = ((r.failed e).1, (r.failed e).2, buf) := by
  rw [drain]; simp only [h, Bool.false_eq_true, ite_false]
  split <;> simp_all

theorem drain_wait (r : Reader) (buf : Bytes) (h : r.dead = false)
    (hp : parse r.server r.window buf = .ok none) : drain r buf = ([], r, buf) := by
  rw [drain]; simp only [h, Bool.false_eq_true, ite_false]
  split <;> simp_all

theorem drain_frame (r : Reader) (buf rest : Bytes) (f : Frame) (h : r.dead = false)
    (hp : parse r.server r.window buf = .ok (some (f, rest))) :
    drain r buf =
      ((onFrame r f).1 ++ (drain (onFrame r f).2 rest).1, (drain (onFrame r f).2 rest).2) := by
  rw [drain]; simp only [h]
  split
  · simp_all
  · split
    · simp_all
    · simp_all
    · next g rest' h' =>
      rw [hp] at h'
      simp only [Except.ok.injEq, Option.some.injEq, Prod.mk.injEq] at h'
      obtain ⟨rfl, rfl⟩ := h'
      rfl

/-- Reads that arrive later continue where the reader stands. -/
theorem drain_append (r : Reader) (buf x : Bytes) :
    drain r (buf ++ x) =
      ((drain r buf).1 ++ (drain (drain r buf).2.1 ((drain r buf).2.2 ++ x)).1,
        (drain (drain r buf).2.1 ((drain r buf).2.2 ++ x)).2) := by
  have mono := parse_append r.server r.window buf x
  cases hd : r.dead with
  | true => simp [drain_dead r _ hd]
  | false =>
    match hp : parse r.server r.window buf with
    | .error e =>
      rw [hp] at mono
      rw [drain_error r _ e hd hp, drain_error r _ e hd mono]
      simp only
      rw [drain_dead _ _ (by simp [Reader.failed])]
      simp
    | .ok none => rw [drain_wait r buf hd hp]; simp
    | .ok (some (f, rest)) =>
      rw [hp] at mono
      have short := parse_shorter _ _ _ _ _ hp
      rw [drain_frame r _ _ f hd hp, drain_frame r _ _ f hd mono,
        drain_append (onFrame r f).2 rest x]
      simp
termination_by buf.length

/-! ## The host's loop over a bounded buffer -/

/-- The unfinished message leaves room for a frame's first two bytes. -/
def Reader.Roomy (r : Reader) : Prop := r.held + 2 ≤ r.cap

theorem parse_fits (server : Bool) (w : Nat) (bs rest : Bytes) (f : Frame)
    (h : parse server w bs = .ok (some (f, rest))) : f.payload.length + 2 ≤ w := by
  unfold parse at h
  split at h
  · next b0 b1 t =>
    simp only at h
    split at h
    · simp at h
    · split at h
      · simp at h
      · split at h
        · simp at h
        · split at h
          · simp at h
          · split at h
            · simp at h
            · unfold frameOf at h
              simp only at h
              split at h
              · simp at h
              · next hf =>
                split at hf
                · simp at hf
                · simp only [Except.ok.injEq, Option.some.injEq, Prod.mk.injEq] at h hf
                  obtain ⟨rfl, _⟩ := h
                  subst hf
                  simp only
                  split <;> simp only [mask_length, List.length_take] <;> omega
  · simp at h

theorem onFrame_roomy (r : Reader) (f : Frame) (room : r.Roomy)
    (fits : f.payload.length + 2 ≤ r.window) : (onFrame r f).2.Roomy := by
  unfold Reader.window at fits
  have step : ∀ m : Open, m.payload.length + f.payload.length + 2 ≤ r.cap →
      (readFragment r m f).2.Roomy := by
    intro m h
    unfold readFragment
    simp only
    split
    · simpa [Reader.failed, Reader.Roomy, Reader.held] using room
    · split
      · simp [Reader.Roomy, Reader.held]; omega
      · split
        · simpa [Reader.failed, Reader.Roomy, Reader.held] using room
        · simp [Reader.Roomy, Reader.held]; omega
  have closes : ∀ payload, (readClose r payload).2.Roomy := by
    intro payload
    unfold readClose
    simp only
    (repeat' split) <;> simpa [Reader.failed, Reader.Roomy, Reader.held] using room
  have fails : ∀ e, (r.failed e).2.Roomy := fun _ => room
  unfold Reader.Roomy at room
  unfold onFrame
  (repeat' split) <;> first
    | exact fails _
    | exact room
    | exact closes _
    | (next m hm _ => apply step; simp [Reader.held, hm] at fits room ⊢; omega)
    | (apply step; simp at fits ⊢; omega)

theorem drain_roomy (r : Reader) (buf : Bytes) (room : r.Roomy) :
    (drain r buf).2.1.Roomy ∧
    ((drain r buf).2.1.dead = false →
      parse (drain r buf).2.1.server (drain r buf).2.1.window (drain r buf).2.2 = .ok none) := by
  rw [drain]
  split
  · next h => exact ⟨room, by simp [h]⟩
  · split
    · exact ⟨room, by simp [Reader.failed]⟩
    · next h => exact ⟨room, fun _ => h⟩
    · next f rest h =>
      have := parse_shorter _ _ _ _ _ h
      exact drain_roomy (onFrame r f).2 rest (onFrame_roomy r f room (parse_fits _ _ _ _ _ h))
termination_by buf.length

/-- S6: a live reader that waits for input has room for at least one byte of it. -/
theorem never_stuck (r : Reader) (buf : Bytes) (room : r.Roomy)
    (live : (drain r buf).2.1.dead = false) :
    (drain r buf).2.2.length < (drain r buf).2.1.window := by
  have h := drain_roomy r buf room
  have hr : 2 ≤ (drain r buf).2.1.window := by
    have := h.1; unfold Reader.Roomy at this; unfold Reader.window; omega
  exact Nat.lt_of_not_le fun full => full_decides _ _ _ hr full (h.2 live)

/-- The host's loop on one network read: `push` what fits, take every message, and push the
rest. `stuck` marks a loop that would spin, since nothing fits and no message comes out. -/
def feed (r : Reader) (buf pending : Bytes) : (List Out × Reader × Bytes) × Bool :=
  let n := min pending.length (r.window - buf.length)
  let next := drain r (buf ++ pending.take n)
  if next.2.1.dead then ((next.1, next.2.1, next.2.2 ++ pending.drop n), false)
  else if _h : pending.length ≤ n then (next, false)
  else if _h' : n = 0 then (next, true)
  else
    let more := feed next.2.1 next.2.2 (pending.drop n)
    ((next.1 ++ more.1.1, more.1.2), more.2)
termination_by pending.length
decreasing_by simp only [List.length_drop]; omega

/-- The reader waits on `buf`, as it does after each `drain`. -/
def Waits (r : Reader) (buf : Bytes) : Prop := r.Roomy ∧ buf.length < r.window

/-- S5, S6: for a buffer of any size, the loop reads what an unbounded buffer reads, and it never
spins. -/
theorem feed_whole (r : Reader) (buf pending : Bytes) (h : Waits r buf) :
    feed r buf pending = (drain r (buf ++ pending), false) := by
  obtain ⟨room, space⟩ := h
  rw [feed]
  simp only
  generalize hn : min pending.length (r.window - buf.length) = n
  have cut : buf ++ pending = (buf ++ pending.take n) ++ pending.drop n := by
    rw [List.append_assoc, List.take_append_drop]
  have whole := drain_append r (buf ++ pending.take n) (pending.drop n)
  rw [← cut] at whole
  split
  · next dead =>
    rw [whole, drain_dead _ _ dead]; simp
  · next live =>
    split
    · next all =>
      rw [List.take_of_length_le all]
    · next more =>
      split
      · next zero => omega
      · next some =>
        have live : (drain r (buf ++ pending.take n)).2.1.dead = false := by simpa using live
        have waits : Waits (drain r (buf ++ pending.take n)).2.1
            (drain r (buf ++ pending.take n)).2.2 :=
          ⟨(drain_roomy r _ room).1, never_stuck r _ room live⟩
        rw [feed_whole _ _ (pending.drop n) waits, whole]
termination_by pending.length
decreasing_by simp only [List.length_drop]; omega

/-- Every network read in turn, until the reader fails. -/
def run (r : Reader) (buf : Bytes) : List Bytes → List Out
  | [] => []
  | chunk :: chunks =>
    let next := (feed r buf chunk).1
    next.1 ++ if next.2.1.dead then [] else run next.2.1 next.2.2 chunks

/-- S5: the messages, the replies and the error depend on the bytes, not on the chunks. -/
theorem split_free (r : Reader) (chunks : List Bytes) (buf : Bytes) (h : Waits r buf)
    (quiet : drain r buf = ([], r, buf)) :
    run r buf chunks = (drain r (buf ++ chunks.flatten)).1 := by
  induction chunks generalizing r buf with
  | nil => simp [run, quiet]
  | cons chunk chunks ih =>
    simp only [run, feed_whole r buf chunk h, List.flatten_cons]
    rw [← List.append_assoc, drain_append r (buf ++ chunk) chunks.flatten]
    split
    · next dead => rw [drain_dead _ _ dead]
    · next live =>
      have live : (drain r (buf ++ chunk)).2.1.dead = false := by simpa using live
      have settled := drain_roomy r (buf ++ chunk) h.1
      rw [ih _ _ ⟨settled.1, never_stuck r _ h.1 live⟩ (drain_wait _ _ live (settled.2 live))]

/-! ## A fragmented message -/

/-- What a peer sends inside a fragmented message: one more fragment, or a ping between them. -/
inductive Piece where
  | data (payload : Bytes)
  | ping (payload : Bytes)

def Piece.frame (key : Option (Nat × Nat × Nat × Nat)) : Piece → Frame
  | .data payload => { fin := false, opcode := 0, key, payload }
  | .ping payload => { fin := true, opcode := 9, key, payload }

def Piece.bytes : Piece → Bytes
  | .data payload => payload
  | .ping _ => []

def Piece.outs : Piece → List Out
  | .data _ => []
  | .ping payload => [.ping payload, .reply 10 payload]

/-- A key exactly when a client writes, and a ping of at most 125 bytes. -/
def Piece.Sendable : Piece → Prop
  | .data _ => True
  | .ping payload => payload.length ≤ 125

/-- One written frame reads as itself, then the bytes after it. -/
theorem drain_encode (r : Reader) (f : Frame) (rest : Bytes) (live : r.dead = false)
    (ok : f.Writable r.server) (fits : r.held + f.payload.length + 14 ≤ r.cap) :
    drain r (encode f ++ rest) =
      ((onFrame r f).1 ++ (drain (onFrame r f).2 rest).1, (drain (onFrame r f).2 rest).2) :=
  drain_frame r _ rest f live
    (decode_encode r.server r.window f rest ok (by unfold Reader.window; omega))

/-- The state of a text's last sequence. A binary message has none. -/
def track (text : Bool) (st : Utf) (bs : Bytes) : Option Utf := if text then utf st bs else some []

theorem track_append (text : Bool) (a b : Bytes) (st : Utf) (h : text = false → st = []) :
    track text st (a ++ b) = (track text st a).bind (track text · b) := by
  cases text with
  | true => simpa [track] using utf_append a b st
  | false => simp [track]

theorem onFrame_ping (server : Bool) (cap : Nat) (m : Open) (payload : Bytes)
    (key : Option (Nat × Nat × Nat × Nat)) (hk : key.isSome = server) (h : payload.length ≤ 125) :
    onFrame { server, cap, message := some m } (Piece.frame key (.ping payload)) =
      ([.ping payload, .reply 10 payload], { server, cap, message := some m }) := by
  have small : ¬ 125 < payload.length := by omega
  subst hk
  cases key <;> simp [onFrame, Piece.frame, small]

theorem onFrame_data (server : Bool) (cap : Nat) (m : Open) (payload : Bytes) (st : Utf)
    (key : Option (Nat × Nat × Nat × Nat)) (hk : key.isSome = server)
    (h : track m.text m.utf payload = some st) :
    onFrame { server, cap, message := some m } (Piece.frame key (.data payload)) =
      ([], { server, cap, message := some ⟨m.text, m.payload ++ payload, st⟩ }) := by
  unfold track at h
  subst hk
  cases key <;> simp [onFrame, readFragment, Piece.frame, h]

/-- S5: a message in any number of fragments, with pings between them, arrives whole after the
pings, when the buffer holds it. A text arrives when its bytes together are valid UTF-8, wherever
a fragment cuts a character. -/
theorem fragments_join (server : Bool) (cap : Nat) (key : Option (Nat × Nat × Nat × Nat))
    (last rest : Bytes) (pieces : List Piece) : ∀ (m : Open),
    key.isSome = server → (∀ p ∈ pieces, p.Sendable) →
    m.payload.length + (pieces.flatMap Piece.bytes).length + last.length + 139 ≤ cap →
    cap < lengths → (m.text = false → m.utf = []) →
    track m.text m.utf (pieces.flatMap Piece.bytes ++ last) = some [] →
    let whole := m.payload ++ pieces.flatMap Piece.bytes ++ last
    let after := drain { server, cap } rest
    drain { server, cap, message := some m }
        ((pieces.flatMap fun p => encode (p.frame key)) ++
          (encode { fin := true, opcode := 0, key, payload := last } ++ rest)) =
      (pieces.flatMap Piece.outs ++ (if m.text then .text whole else .binary whole) :: after.1,
        after.2) := by
  induction pieces with
  | nil =>
    intro m hk _ fits small binary good
    simp only [List.flatMap_nil, List.nil_append, List.length_nil, List.append_nil] at *
    rw [drain_encode]
    · cases server <;> cases ht : m.text <;> simp_all [onFrame, readFragment, track]
    · rfl
    · exact ⟨rfl, rfl, by simp only; omega, hk⟩
    · simp [Reader.held]; omega
  | cons p pieces ih =>
    intro m hk hs fits small binary good
    have hp := hs p List.mem_cons_self
    simp only [List.flatMap_cons, List.append_assoc] at *
    cases p with
    | ping payload =>
      simp only [Piece.Sendable] at hp
      simp only [Piece.bytes, List.nil_append] at *
      rw [drain_encode]
      · have next := ih m hk (fun q hq => hs q (List.mem_cons_of_mem _ hq)) fits small binary good
        rw [onFrame_ping server cap m payload key hk hp]; simp only
        rw [next]
        simp [Piece.outs]
      · rfl
      · exact ⟨rfl, rfl, by simp only [Piece.frame, lengths]; omega, hk⟩
      · simp [Reader.held, Piece.frame]; omega
    | data payload =>
      simp only [Piece.bytes, List.length_append] at *
      rw [track_append _ _ _ _ binary] at good
      cases ht : track m.text m.utf payload with
      | none => simp [ht] at good
      | some st =>
        simp only [ht, Option.bind_some] at good
        have bin : m.text = false → st = [] := by
          intro h; simp [track, h] at ht; exact ht
        rw [drain_encode]
        · have next := ih { text := m.text, payload := m.payload ++ payload, utf := st } hk
            (fun q hq => hs q (List.mem_cons_of_mem _ hq))
            (by simp only [List.length_append]; omega) small bin good
          rw [onFrame_data server cap m payload st key hk ht]; simp only
          rw [next]
          simp [Piece.outs]
        · rfl
        · exact ⟨rfl, rfl, by simp only [Piece.frame]; omega, hk⟩
        · simp [Reader.held, Piece.frame]; omega

/-! ## What the reader refuses -/

/-- The open text's state is the one its bytes leave. -/
def Tracked (r : Reader) : Prop := ∀ m, r.message = some m → m.text = true →
  utf [] m.payload = some m.utf

/-- S7: every text that leaves the reader is valid UTF-8, whatever the peer sent. -/
theorem text_is_valid (r : Reader) (f : Frame) (h : Tracked r) :
    (∀ p, .text p ∈ (onFrame r f).1 → valid p = true) ∧ Tracked (onFrame r f).2 := by
  have step : ∀ m : Open, (m.text = true → utf [] m.payload = some m.utf) →
      (∀ p, .text p ∈ (readFragment r m f).1 → valid p = true) ∧
        Tracked (readFragment r m f).2 := by
    intro m hm
    have whole : m.text = true → utf [] (m.payload ++ f.payload) = utf m.utf f.payload := by
      intro ht; simp [utf_append, hm ht]
    unfold readFragment
    simp only
    split
    · exact ⟨by simp [Reader.failed], h⟩
    · next st hst =>
      split
      · refine ⟨by simp, ?_⟩
        intro m' e ht
        simp only [Option.some.injEq] at e
        subst e
        simp only at ht ⊢
        rw [whole ht]; simpa [ht] using hst
      · split
        · exact ⟨by simp [Reader.failed], h⟩
        · next done =>
          refine ⟨?_, by simp [Tracked]⟩
          intro p hp
          cases ht : m.text <;> simp [ht] at hp
          subst hp
          simp [ht] at hst
          simp at done
          simp [valid, whole ht, hst, done]
  have closes : ∀ payload, (∀ p, .text p ∈ (readClose r payload).1 → valid p = true) ∧
      Tracked (readClose r payload).2 := by
    intro payload
    unfold readClose
    simp only
    (repeat' split) <;> exact ⟨by simp [Reader.failed], h⟩
  unfold onFrame
  split
  · exact ⟨by simp [Reader.failed], h⟩
  · split
    · exact ⟨by simp [Reader.failed], h⟩
    · split
      · exact ⟨by simp [Reader.failed], h⟩
      · split
        · split
          · exact ⟨by simp [Reader.failed], h⟩
          · split
            · exact ⟨by simp [Reader.failed], h⟩
            · split
              · exact ⟨by split <;> simp, h⟩
              · split
                · exact ⟨by simp, h⟩
                · exact closes _
        · split
          · next m hm =>
            split
            · exact step m (h m hm)
            · exact ⟨by simp [Reader.failed], h⟩
          · split
            · exact ⟨by simp [Reader.failed], h⟩
            · exact step _ (by simp [utf])

/-- S8: after the peer's close, every further frame is an error. -/
theorem closed_is_quiet (r : Reader) (f : Frame)
    (h : r.conn = .closedByPeer ∨ r.conn = .acknowledged) :
    (onFrame r f).1 = [.fail .ReceivedAfterClosing] := by
  simp [onFrame, h, Reader.failed]

/-! ## The executable model

`lean --run Websocket.lean CASES` reads one case per line. `read ROLE CAP` starts a reader, then
each token is a chunk in hex, `-` for an empty one, or `close` for a close that the host sends. It
prints what the reader emits, then its unread and held bytes after each chunk. `write FIN OP LEN
KEY` prints the header of a frame with that payload length. -/

def hexDigit (c : Char) : Nat :=
  if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10

def unhex : List Char → Bytes
  | a :: b :: rest => (hexDigit a * 16 + hexDigit b) :: unhex rest
  | _ => []

def hex (bs : Bytes) : String :=
  String.ofList (bs.flatMap fun b => [Nat.digitChar (b / 16), Nat.digitChar (b % 16)])

def Out.render : Out → String
  | .text p => s!"text:{hex p};"
  | .binary p => s!"binary:{hex p};"
  | .ping p => s!"ping:{hex p};"
  | .pong p => s!"pong:{hex p};"
  | .close none => "close;"
  | .close (some (code, reason)) => s!"close:{code}:{hex reason};"
  | .reply op p => s!"reply:{op}:{hex p};"
  | .fail e => s!"{((reprStr e).splitOn ".").getLast!};"

def answerRead (server : Bool) (cap : Nat) (tokens : List String) : String := Id.run do
  let mut r : Reader := { server, cap }
  let mut buf : Bytes := []
  let mut out := ""
  for token in tokens do
    if token = "close" then
      if r.conn = .active then r := { r with conn := .closedByUs }
      continue
    let ((outs, next, rest), stuck) := feed r buf (unhex token.toList)
    r := next
    buf := rest
    out := out ++ String.join (outs.map Out.render)
    if stuck then return out ++ "stuck"
    if r.dead then return out
    out := out ++ s!"{buf.length},{r.held} "
  return out

def answer (line : String) : String :=
  match (line.splitOn " ").filter (· ≠ "") with
  | "read" :: role :: cap :: tokens => answerRead (role = "server") (cap.toNat?.getD 0) tokens
  | ["write", fin, op, len, key] =>
    let key := match unhex key.toList with
      | [a, b, c, d] => some (a, b, c, d)
      | _ => none
    let (b1, ext) := writeLength (maskBit key) (len.toNat?.getD 0)
    hex (((if fin = "1" then 128 else 0) + op.toNat?.getD 0) :: b1 :: ext ++ keyBytes key)
  | _ => "bad case"

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Websocket.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
