/-
What a hand remembers of the requests it answered, for any bounds, any replies and any order of
requests, ends, acks and reconnects. `Hands.tla` lets the hand keep every reply, so this file is the
proof of the bounds: H2, H3 and H5 on the hand's side.

`Memory` is `src/hand/memory.blood`, rule for rule, with the length of a reply in place of its text.
`World` adds the calls that run and what a brain may still ask about. `runs_once` shows that a
resumable request runs at most once until its ack, although the hand forgets replies, ids and exact
ranges. `resume_is_honest` shows that the hand never reports a call that ran as not received.
`tests/labs/memory_model_lab.zig` compares the model with the Zig code.
-/

structure Key where
  session : Nat
  id : Nat
  deriving DecidableEq

/-- The key as one number, `Range.number` in the hand. -/
def Key.number (k : Key) : Nat := k.session * 2 ^ 64 + k.id

abbrev Range := Nat × Nat

structure Bounds where
  kept : Nat
  dropped : Nat
  bytes : Nat

structure Memory where
  /-- Kept replies with their sizes, oldest first. -/
  kept : List (Key × Nat) := []
  /-- Requests that ran and whose reply is not kept, oldest first. True for one the bounds
  dropped, and false for one sent without `resumable`. -/
  dropped : List (Key × Bool) := []
  forgotten : Nat := 0
  expired : List Range := []

inductive Answer where
  | reply | runs | not_kept | not_resumable | fresh
  deriving DecidableEq, Repr

/-! ## Ranges -/

def inside : List Range → Nat → Bool
  | [], _ => false
  | (first, last) :: rest, n =>
    if n < first then false else if n ≤ last then true else inside rest n

/-- `n` joins the range beside it, or becomes one. -/
def enter (n : Nat) : List Range → List Range
  | [] => [(n, n)]
  | (first, last) :: rest =>
    if last < n then
      if last + 1 = n then
        match rest with
        | (first', last') :: more =>
          if first' = n + 1 then (first, last') :: more else (first, n) :: (first', last') :: more
        | [] => [(first, n)]
      else (first, last) :: enter n rest
    else if first ≤ n then (first, last) :: rest
    else if first = n + 1 then (n, last) :: rest
    else (n, n) :: (first, last) :: rest

def gaps : List Range → List Nat
  | a :: b :: rest => (b.1 - a.2) :: gaps (b :: rest)
  | _ => []

/-- The first smallest number, as its index and its value. -/
def least : List Nat → Nat × Nat
  | [] => (0, 0)
  | [g] => (0, g)
  | g :: g' :: rest =>
    let (i, v) := least (g' :: rest)
    if v < g then (i + 1, v) else (0, g)

/-- Joins range `i` and the one after it, with the gap between them. -/
def join : Nat → List Range → List Range
  | 0, a :: b :: rest => (a.1, b.2) :: rest
  | i + 1, a :: rest => a :: join i rest
  | _, rs => rs

/-- Past `max` ranges, the two with the smallest gap become one. -/
def expire (max n : Nat) (rs : List Range) : List Range :=
  let next := enter n rs
  if next.length ≤ max then next else join (least (gaps next)).1 next

/-! ## The memory -/

/-- Sets `key` in place, or adds it last, as the hand's ordered map does. -/
def put (key : Key) (resumable : Bool) : List (Key × Bool) → List (Key × Bool)
  | [] => [(key, resumable)]
  | (k, r) :: rest => if k = key then (key, resumable) :: rest else (k, r) :: put key resumable rest

def lookup (key : Key) : List (Key × Bool) → Option Bool
  | [] => none
  | (k, r) :: rest => if k = key then some r else lookup key rest

/-- Remembers a request that ran and whose reply is not kept. -/
def Memory.drop (b : Bounds) (m : Memory) (key : Key) (resumable : Bool) : Memory :=
  let room : Memory := match m.dropped with
    | [] => m
    | (oldest, r) :: rest =>
      if m.dropped.length = b.dropped then
        { m with
          dropped := rest
          forgotten := max m.forgotten oldest.id
          expired := if r then expire b.dropped oldest.number m.expired else m.expired }
      else m
  { room with dropped := put key resumable room.dropped }

def bytes (kept : List (Key × Nat)) : Nat := (kept.map (·.2)).sum

/-- Drops the oldest kept replies while the bounds are passed, never the newest. -/
def Memory.shrink (b : Bounds) : Nat → Memory → Memory
  | 0, m => m
  | fuel + 1, m =>
    match m.kept with
    | (oldest, _) :: next :: rest =>
      if b.kept < m.kept.length ∨ b.bytes < bytes m.kept then
        Memory.shrink b fuel (Memory.drop b { m with kept := next :: rest } oldest true)
      else m
    | _ => m

/-- Keeps the reply of a resumable request, and only the id of any other. -/
def Memory.keep (b : Bounds) (m : Memory) (key : Key) (size : Nat) (resumable : Bool) : Memory :=
  if resumable = false then m.drop b key false
  else
    let kept := m.kept.filter (fun e => e.1 ≠ key) ++ [(key, size)]
    Memory.shrink b kept.length { m with kept }

/-- A call ends. One without a `size` ended without a reply, as when the hand found no memory for
it, and only its id is remembered. -/
def Memory.ended (b : Bounds) (m : Memory) (key : Key) (size : Option Nat) (resumable : Bool) :
    Memory :=
  match size with
  | some size => m.keep b key size resumable
  | none => m.drop b key resumable

def Memory.acked (m : Memory) (ids : List Nat) : Memory :=
  { m with kept := m.kept.filter fun e => e.1.id ∉ ids }

def Memory.repeated (m : Memory) (key : Key) (runs : Bool) : Answer :=
  if m.kept.any (fun e => e.1 = key) then .reply
  else if lookup key m.dropped = some true then .not_kept
  else if runs then .runs
  else if inside m.expired key.number then .not_kept
  else .fresh

def Memory.resumed (m : Memory) (id : Nat) (runs : Bool) : Answer :=
  match m.kept.filter (fun e => e.1.id = id) with
  | [_] => .reply
  | _ :: _ :: _ => .not_kept
  | [] =>
    match m.dropped.find? (fun e => e.1.id = id) with
    | some (_, true) => .not_kept
    | some (_, false) => .not_resumable
    | none => if runs then .runs else if id ≤ m.forgotten then .not_kept else .fresh

/-! ## The ranges lose no id -/

/-- The ranges are apart by more than one id and in order. -/
def Apart : List Range → Prop
  | [] => True
  | r :: rest => r.1 ≤ r.2 ∧ (∀ s ∈ rest, r.2 + 1 < s.1) ∧ Apart rest

def Covers (rs : List Range) (n : Nat) : Prop := ∃ r ∈ rs, r.1 ≤ n ∧ n ≤ r.2

theorem inside_of_covers {rs : List Range} (h : Apart rs) {n : Nat} (c : Covers rs n) :
    inside rs n = true := by
  induction rs with
  | nil => obtain ⟨r, hr, _⟩ := c; cases hr
  | cons r rest ih =>
    obtain ⟨first, last⟩ := r
    obtain ⟨own, far, rest'⟩ := h
    obtain ⟨s, hs, lo, hi⟩ := c
    simp only [inside]
    rcases List.mem_cons.1 hs with rfl | hs
    · simp only at lo hi
      rw [ite_eq_right (by omega), ite_eq_left hi]
    · have := far s hs
      simp only at this own
      rw [ite_eq_right (by omega), ite_eq_right (by omega)]
      exact ih rest' ⟨s, hs, lo, hi⟩

/-- An entry keeps the ranges apart, none before `low`, and covers every id it covered and `n`. -/
theorem enter_covers {n : Nat} {rs : List Range} (h : Apart rs) :
    Apart (enter n rs) ∧ (∀ x, Covers rs x ∨ x = n → Covers (enter n rs) x) ∧
      (enter n rs).length ≤ rs.length + 1 ∧
        ∀ low, low < n → (∀ s ∈ rs, low < s.1) → ∀ s ∈ enter n rs, low < s.1 := by
  induction rs with
  | nil =>
    refine ⟨⟨Nat.le_refl _, by simp, trivial⟩, ?_, by simp [enter], by simp [enter]⟩
    rintro x (⟨r, hr, _⟩ | rfl)
    · cases hr
    · exact ⟨(x, x), by simp [enter], Nat.le_refl _, Nat.le_refl _⟩
  | cons r rest ih =>
    obtain ⟨first, last⟩ := r
    obtain ⟨own, far, apart⟩ := h
    have ⟨a, c, l, w⟩ := ih apart
    simp only at own far
    simp only [enter]
    split
    · next past =>
      split
      · next beside =>
        cases rest with
        | nil =>
          refine ⟨⟨by simp only; omega, by simp, trivial⟩, ?_, by simp, ?_⟩
          · rintro x (⟨r, hr, lo, hi⟩ | rfl)
            · simp only [List.mem_singleton] at hr; subst hr
              exact ⟨(first, n), by simp, lo, by simp only at hi ⊢; omega⟩
            · exact ⟨(first, x), by simp, by simp only; omega, Nat.le_refl _⟩
          · intro low _ all s hs
            simp only [List.mem_singleton] at hs; subst hs
            exact all (first, last) (by simp)
        | cons next more =>
          obtain ⟨first', last'⟩ := next
          obtain ⟨own', far', apart'⟩ := apart
          have near := far (first', last') (by simp)
          simp only at own' far' near ⊢
          split
          · next touch =>
            refine ⟨⟨by simp only; omega, ?_, apart'⟩, ?_, by simp, ?_⟩
            · intro s hs; exact far' s hs
            · rintro x (⟨r, hr, lo, hi⟩ | rfl)
              · rcases List.mem_cons.1 hr with rfl | hr
                · exact ⟨(first, last'), by simp, lo, by simp only at hi ⊢; omega⟩
                · rcases List.mem_cons.1 hr with rfl | hr
                  · exact ⟨(first, last'), by simp, by simp only at lo ⊢; omega, hi⟩
                  · exact ⟨r, by simp [hr], lo, hi⟩
              · exact ⟨(first, last'), by simp, by simp only; omega, by simp only; omega⟩
            · intro low _ all s hs
              rcases List.mem_cons.1 hs with rfl | hs
              · exact all (first, last) (by simp)
              · exact all s (by simp [hs])
          · next apart2 =>
            refine ⟨⟨by simp only; omega, ?_, own', far', apart'⟩, ?_, by simp, ?_⟩
            · intro s hs
              rcases List.mem_cons.1 hs with rfl | hs
              · simp only; omega
              · have := far' s hs; simp only; omega
            · rintro x (⟨r, hr, lo, hi⟩ | rfl)
              · rcases List.mem_cons.1 hr with rfl | hr
                · exact ⟨(first, n), by simp, lo, by simp only at hi ⊢; omega⟩
                · exact ⟨r, List.mem_cons_of_mem _ hr, lo, hi⟩
              · exact ⟨(first, x), by simp, by simp only; omega, Nat.le_refl _⟩
            · intro low _ all s hs
              rcases List.mem_cons.1 hs with rfl | hs
              · exact all (first, last) (by simp)
              · exact all s (List.mem_cons_of_mem _ hs)
      · next far2 =>
        refine ⟨⟨own, w (last + 1) (by omega) far, a⟩, ?_, by simp only [List.length_cons]; omega, ?_⟩
        · rintro x (⟨r, hr, lo, hi⟩ | rfl)
          · rcases List.mem_cons.1 hr with rfl | hr
            · exact ⟨_, List.mem_cons_self, lo, hi⟩
            · obtain ⟨s, hs, b⟩ := c x (Or.inl ⟨r, hr, lo, hi⟩)
              exact ⟨s, List.mem_cons_of_mem _ hs, b⟩
          · obtain ⟨s, hs, b⟩ := c x (Or.inr rfl)
            exact ⟨s, List.mem_cons_of_mem _ hs, b⟩
        · intro low hl all s hs
          rcases List.mem_cons.1 hs with rfl | hs
          · exact all _ List.mem_cons_self
          · exact w low hl (fun s hs => all s (List.mem_cons_of_mem _ hs)) s hs
    · next upto =>
      split
      · next within =>
        refine ⟨⟨own, far, apart⟩, ?_, by simp, ?_⟩
        · rintro x (c | rfl)
          · exact c
          · exact ⟨_, List.mem_cons_self, within, by simp only; omega⟩
        · intro low _ all; exact all
      · split
        · next touch =>
          refine ⟨⟨by simp only; omega, far, apart⟩, ?_, by simp, ?_⟩
          · rintro x (⟨r, hr, lo, hi⟩ | rfl)
            · rcases List.mem_cons.1 hr with rfl | hr
              · exact ⟨(n, last), by simp, by simp only at lo ⊢; omega, hi⟩
              · exact ⟨r, List.mem_cons_of_mem _ hr, lo, hi⟩
            · exact ⟨(x, last), by simp, Nat.le_refl _, by simp only; omega⟩
          · intro low hl all s hs
            rcases List.mem_cons.1 hs with rfl | hs
            · exact hl
            · exact all s (List.mem_cons_of_mem _ hs)
        · next far2 =>
          refine ⟨⟨Nat.le_refl _, ?_, own, far, apart⟩, ?_, by simp, ?_⟩
          · intro s hs
            rcases List.mem_cons.1 hs with rfl | hs
            · simp only; omega
            · have := far s hs; simp only; omega
          · rintro x (⟨r, hr, lo, hi⟩ | rfl)
            · exact ⟨r, List.mem_cons_of_mem _ hr, lo, hi⟩
            · exact ⟨(x, x), by simp, Nat.le_refl _, Nat.le_refl _⟩
          · intro low hl all s hs
            rcases List.mem_cons.1 hs with rfl | hs
            · exact hl
            · exact all s hs

/-- A join covers every id that the two ranges covered, whichever two they are. -/
theorem join_covers : ∀ (i : Nat) (rs : List Range), Apart rs →
    Apart (join i rs) ∧ (∀ x, Covers rs x → Covers (join i rs) x) ∧
      (i + 1 < rs.length → (join i rs).length + 1 = rs.length) ∧
        ∀ low, (∀ s ∈ rs, low < s.1) → ∀ s ∈ join i rs, low < s.1 := by
  intro i
  induction i with
  | zero =>
    intro rs h
    match rs, h with
    | [], h => exact ⟨h, fun _ c => c, by simp, fun _ all => all⟩
    | [a], h => exact ⟨h, fun _ c => c, by simp, fun _ all => all⟩
    | a :: b :: rest, ⟨own, far, own', far', apart⟩ =>
      have near := far b (by simp)
      refine ⟨⟨by simp only; omega, far', apart⟩, ?_, by simp [join], ?_⟩
      · rintro x ⟨r, hr, lo, hi⟩
        rcases List.mem_cons.1 hr with rfl | hr
        · exact ⟨(r.1, b.2), by simp [join], lo, by simp only; omega⟩
        · rcases List.mem_cons.1 hr with rfl | hr
          · exact ⟨(a.1, r.2), by simp [join], by simp only; omega, hi⟩
          · exact ⟨r, by simp [join, hr], lo, hi⟩
      · intro low all s hs
        simp only [join] at hs
        rcases List.mem_cons.1 hs with rfl | hs
        · exact all a (by simp)
        · exact all s (by simp [hs])
  | succ i ih =>
    intro rs h
    match rs, h with
    | [], h => exact ⟨h, fun _ c => c, by simp, fun _ all => all⟩
    | a :: rest, ⟨own, far, apart⟩ =>
      have ⟨p, q, l, w⟩ := ih rest apart
      simp only [join]
      refine ⟨⟨own, w _ far, p⟩, ?_, ?_, ?_⟩
      · rintro x ⟨r, hr, lo, hi⟩
        rcases List.mem_cons.1 hr with rfl | hr
        · exact ⟨r, List.mem_cons_self, lo, hi⟩
        · obtain ⟨s, hs, b⟩ := q x ⟨r, hr, lo, hi⟩
          exact ⟨s, List.mem_cons_of_mem _ hs, b⟩
      · intro hi; simp only [List.length_cons] at hi ⊢; have := l (by omega); omega
      · intro low all s hs
        rcases List.mem_cons.1 hs with rfl | hs
        · exact all _ List.mem_cons_self
        · exact w low (fun s hs => all s (List.mem_cons_of_mem _ hs)) s hs

theorem least_inside : ∀ gs : List Nat, gs ≠ [] → (least gs).1 < gs.length := by
  intro gs
  induction gs with
  | nil => intro h; exact absurd rfl h
  | cons g rest ih =>
    intro _
    cases rest with
    | nil => simp [least]
    | cons g' rest =>
      have := ih (by simp)
      simp only [least]
      split
      · simp only [List.length_cons] at this ⊢; omega
      · simp

theorem gaps_length : ∀ rs : List Range, (gaps rs).length = rs.length - 1
  | [] => rfl
  | [_] => rfl
  | a :: b :: rest => by
    have := gaps_length (b :: rest)
    simp only [gaps, List.length_cons] at this ⊢; omega

theorem expire_covers {max n : Nat} (positive : 0 < max) {rs : List Range} (h : Apart rs)
    (small : rs.length ≤ max) :
    Apart (expire max n rs) ∧ (expire max n rs).length ≤ max ∧
      ∀ x, Covers rs x ∨ x = n → Covers (expire max n rs) x := by
  have ⟨a, c, l, _⟩ := enter_covers (n := n) h
  simp only [expire]
  split
  · next fits => exact ⟨a, fits, c⟩
  · next full =>
    have ⟨a', c', l', _⟩ := join_covers (least (gaps (enter n rs))).1 _ a
    have some : gaps (enter n rs) ≠ [] := by
      intro e; have := gaps_length (enter n rs); rw [e] at this; simp at this; omega
    have i := least_inside _ some
    rw [gaps_length] at i
    have := l' (by omega)
    exact ⟨a', by omega, fun x hx => c' x (c x hx)⟩

/-! ## What the memory keeps -/

theorem lookup_put (key k : Key) (r : Bool) (es : List (Key × Bool)) :
    lookup k (put key r es) = if key = k then some r else lookup k es := by
  induction es with
  | nil => simp [put, lookup]
  | cons e es ih =>
    obtain ⟨k', r'⟩ := e
    simp only [put]
    by_cases same : k' = key
    · subst same; simp only [ite_true, lookup]; split <;> rfl
    · simp only [same, ite_false, lookup, ih]
      split
      · next e => subst e; rw [ite_eq_right (fun c => same c.symm)]
      · rfl

theorem put_length (key : Key) (r : Bool) (es : List (Key × Bool)) :
    (put key r es).length ≤ es.length + 1 := by
  induction es with
  | nil => simp [put]
  | cons e es ih => simp only [put]; split <;> simp only [List.length_cons] <;> omega

theorem mem_put {key : Key} {r : Bool} {es : List (Key × Bool)} {id : Nat}
    (h : key.id = id ∨ ∃ e ∈ es, e.1.id = id) : ∃ e ∈ put key r es, e.1.id = id := by
  induction es with
  | nil =>
    rcases h with h | ⟨e, he, _⟩
    · exact ⟨(key, r), by simp [put], h⟩
    · cases he
  | cons e es ih =>
    simp only [put]
    split
    · next same =>
      rcases h with h | ⟨x, hx, hid⟩
      · exact ⟨(key, r), by simp, h⟩
      · rcases List.mem_cons.1 hx with rfl | hx
        · exact ⟨(key, r), by simp, by simp only [← same]; exact hid⟩
        · exact ⟨x, List.mem_cons_of_mem _ hx, hid⟩
    · rcases h with h | ⟨x, hx, hid⟩
      · obtain ⟨y, hy, b⟩ := ih (Or.inl h)
        exact ⟨y, List.mem_cons_of_mem _ hy, b⟩
      · rcases List.mem_cons.1 hx with rfl | hx
        · exact ⟨_, List.mem_cons_self, hid⟩
        · obtain ⟨y, hy, b⟩ := ih (Or.inr ⟨x, hx, hid⟩)
          exact ⟨y, List.mem_cons_of_mem _ hy, b⟩

/-- A repeat of `key` does not run it. -/
def Safe (m : Memory) (key : Key) : Prop :=
  (∃ e ∈ m.kept, e.1 = key) ∨ lookup key m.dropped = some true ∨ Covers m.expired key.number

/-- A `resume` of `id` does not report that it was never received. -/
def Seen (m : Memory) (id : Nat) : Prop :=
  (∃ e ∈ m.kept, e.1.id = id) ∨ (∃ e ∈ m.dropped, e.1.id = id) ∨ id ≤ m.forgotten

structure Fits (b : Bounds) (m : Memory) : Prop where
  dropped : m.dropped.length ≤ b.dropped
  expired : m.expired.length ≤ b.dropped
  apart : Apart m.expired

/-- The memory drops a reply: its id stays safe and seen, and so does every other. -/
theorem drop_keeps {b : Bounds} (positive : 0 < b.dropped) {m : Memory} (h : Fits b m) (key : Key)
    (r : Bool) :
    Fits b (m.drop b key r) ∧ (m.drop b key r).kept = m.kept ∧ Seen (m.drop b key r) key.id ∧
      (r = true → Safe (m.drop b key r) key) ∧ (∀ id, Seen m id → Seen (m.drop b key r) id) ∧
        ∀ k, k ≠ key ∨ r = true → Safe m k → Safe (m.drop b key r) k := by
  -- What a put does to a memory with room.
  have go : ∀ n : Memory, n.dropped.length + 1 ≤ b.dropped → n.expired.length ≤ b.dropped →
      Apart n.expired → n.kept = m.kept → (∀ id, Seen m id → Seen n id) → (∀ k, Safe m k → Safe n k) →
      let out : Memory := { n with dropped := put key r n.dropped }
      Fits b out ∧ out.kept = m.kept ∧ Seen out key.id ∧ (r = true → Safe out key) ∧
        (∀ id, Seen m id → Seen out id) ∧ ∀ k, k ≠ key ∨ r = true → Safe m k → Safe out k := by
    intro n room ranges apart kept seen safe
    have len := put_length key r n.dropped
    refine ⟨⟨by simp only; omega, ranges, apart⟩, kept, ?_, ?_, ?_, ?_⟩
    · exact Or.inr (Or.inl (mem_put (Or.inl rfl)))
    · intro e; subst e; exact Or.inr (Or.inl (by simp [lookup_put]))
    · intro id s
      rcases seen id s with x | x | x
      · exact Or.inl x
      · exact Or.inr (Or.inl (mem_put (Or.inr x)))
      · exact Or.inr (Or.inr x)
    · intro k ok s
      rcases safe k s with x | x | x
      · exact Or.inl x
      · refine Or.inr (Or.inl ?_)
        simp only [lookup_put]
        split
        · next e => rcases ok with ok | ok
                    · exact absurd e.symm ok
                    · rw [ok]
        · exact x
      · exact Or.inr (Or.inr x)
  have ⟨h1, h2, h3⟩ := h
  simp only [Memory.drop]
  cases d : m.dropped with
  | nil =>
    have := go m (by rw [d]; simp; omega) h2 h3 rfl (fun _ s => s) (fun _ s => s)
    simpa only [d] using this
  | cons oldest rest =>
    obtain ⟨old, r'⟩ := oldest
    rw [d] at h1
    simp only
    split
    · next full =>
      have e := expire_covers (n := old.number) positive h3 h2
      refine go _ (by simpa using h1) ?_ ?_ rfl ?_ ?_
      · cases r'
        · exact h2
        · exact e.2.1
      · cases r'
        · exact h3
        · exact e.1
      · intro id s
        rcases s with x | ⟨x, hx, hid⟩ | x
        · exact Or.inl x
        · rw [d] at hx
          rcases List.mem_cons.1 hx with rfl | hx
          · exact Or.inr (Or.inr (by simp only at hid ⊢; omega))
          · exact Or.inr (Or.inl ⟨x, hx, hid⟩)
        · exact Or.inr (Or.inr (by simp only; omega))
      · intro k s
        rcases s with x | x | x
        · exact Or.inl x
        · rw [d] at x
          simp only [lookup] at x
          split at x
          · next same =>
            injection x with x; subst x; subst same
            exact Or.inr (Or.inr (e.2.2 _ (Or.inr rfl)))
          · exact Or.inr (Or.inl x)
        · refine Or.inr (Or.inr ?_)
          cases r'
          · exact x
          · exact e.2.2 _ (Or.inl x)
    · next roomy =>
      have := go m (by rw [d]; simp only [List.length_cons] at h1 roomy ⊢; omega) h2 h3 rfl
        (fun _ s => s) (fun _ s => s)
      simpa only [d] using this

/-- Shrinking loses no reply without remembering its id, and ends within the bounds. -/
theorem shrink_keeps {b : Bounds} (positive : 0 < b.dropped) : ∀ (fuel : Nat) (m : Memory),
    Fits b m → Fits b (m.shrink b fuel) ∧ (∀ id, Seen m id → Seen (m.shrink b fuel) id) ∧
      (∀ k, Safe m k → Safe (m.shrink b fuel) k) ∧
        (m.kept.length ≤ fuel → 0 < b.kept → (m.shrink b fuel).kept.length ≤ b.kept ∧
          ((m.shrink b fuel).kept.length ≤ 1 ∨ bytes (m.shrink b fuel).kept ≤ b.bytes)) ∧
            ∀ e, m.kept.getLast? = some e → (m.shrink b fuel).kept.getLast? = some e := by
  intro fuel
  induction fuel with
  | zero =>
    intro m h
    refine ⟨h, fun _ s => s, fun _ s => s, ?_, fun _ e => e⟩
    intro l _; simp only [Memory.shrink]; omega
  | succ fuel ih =>
    intro m h
    simp only [Memory.shrink]
    split
    · next oldest size next rest k =>
      split
      · next over =>
        have d := drop_keeps (b := b) positive (m := { m with kept := next :: rest })
          ⟨h.dropped, h.expired, h.apart⟩ oldest true
        have ⟨f, seen, safe, small, newest⟩ := ih _ d.1
        refine ⟨f, ?_, ?_, ?_, ?_⟩
        · intro id s
          apply seen
          rcases s with ⟨e, he, hid⟩ | x | x
          · rw [k] at he
            rcases List.mem_cons.1 he with rfl | he
            · simp only at hid; subst hid; exact d.2.2.1
            · exact d.2.2.2.2.1 id (Or.inl ⟨e, he, hid⟩)
          · exact d.2.2.2.2.1 id (Or.inr (Or.inl x))
          · exact d.2.2.2.2.1 id (Or.inr (Or.inr x))
        · intro key s
          apply safe
          rcases s with ⟨e, he, same⟩ | x | x
          · rw [k] at he
            rcases List.mem_cons.1 he with rfl | he
            · simp only at same; subst same; exact d.2.2.2.1 rfl
            · exact d.2.2.2.2.2 key (Or.inr rfl) (Or.inl ⟨e, he, same⟩)
          · exact d.2.2.2.2.2 key (Or.inr rfl) (Or.inr (Or.inl x))
          · exact d.2.2.2.2.2 key (Or.inr rfl) (Or.inr (Or.inr x))
        · intro l positive'
          refine small ?_ positive'
          rw [d.2.1]; rw [k] at l; simp only [List.length_cons] at l ⊢; omega
        · intro e last
          refine newest e ?_
          rw [d.2.1]; rw [k] at last; simpa [List.getLast?_cons_cons] using last
      · next within =>
        refine ⟨h, fun _ s => s, fun _ s => s, ?_, fun _ e => e⟩
        intro _ _; omega
    · next single =>
      refine ⟨h, fun _ s => s, fun _ s => s, ?_, fun _ e => e⟩
      intro _ _
      have : m.kept.length ≤ 1 := by
        cases k : m.kept with
        | nil => simp
        | cons a rest =>
          cases rest with
          | nil => simp
          | cons c rest => exact absurd k (single a.1 a.2 c rest)
      omega

/-- The memory keeps its bounds, whatever ends in whatever order. -/
structure Good (b : Bounds) (m : Memory) : Prop extends Fits b m where
  kept : m.kept.length ≤ b.kept
  bytes : m.kept.length ≤ 1 ∨ bytes m.kept ≤ b.bytes

theorem keep_keeps {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped) {m : Memory}
    (h : Good b m) (key : Key) (size : Nat) (resumable : Bool) :
    Good b (m.keep b key size resumable) ∧ Seen (m.keep b key size resumable) key.id ∧
      (resumable = true → Safe (m.keep b key size resumable) key ∧
        (m.keep b key size resumable).kept.getLast? = some (key, size)) ∧
        (∀ id, Seen m id → Seen (m.keep b key size resumable) id) ∧
          ∀ k, k ≠ key ∨ resumable = true → Safe m k → Safe (m.keep b key size resumable) k := by
  simp only [Memory.keep]
  split
  · next plain =>
    subst plain
    have d := drop_keeps positive h.toFits key false
    refine ⟨⟨d.1, ?_, ?_⟩, d.2.2.1, by simp, d.2.2.2.2.1, d.2.2.2.2.2⟩
    · rw [d.2.1]; exact h.kept
    · rw [d.2.1]; exact h.bytes
  · next plain =>
    have res : resumable = true := by simpa using plain
    have ⟨f, seen, safe, small, newest⟩ := shrink_keeps positive
      (m.kept.filter (fun e => e.1 ≠ key) ++ [(key, size)]).length
      { m with kept := m.kept.filter (fun e => e.1 ≠ key) ++ [(key, size)] }
      ⟨h.dropped, h.expired, h.apart⟩
    have within := small (Nat.le_refl _) room
    have here : (key, size) ∈ m.kept.filter (fun e => e.1 ≠ key) ++ [(key, size)] := by simp
    refine ⟨⟨f, within.1, within.2⟩, seen _ (Or.inl ⟨_, here, rfl⟩), ?_, ?_, ?_⟩
    · intro _
      exact ⟨safe _ (Or.inl ⟨_, here, rfl⟩), newest _ (by simp)⟩
    · intro id s
      apply seen
      rcases s with ⟨e, he, hid⟩ | x | x
      · by_cases same : e.1 = key
        · exact Or.inl ⟨_, here, by simp only [← same]; exact hid⟩
        · exact Or.inl ⟨e, by simp [he, same], hid⟩
      · exact Or.inr (Or.inl x)
      · exact Or.inr (Or.inr x)
    · intro k _ s
      apply safe
      rcases s with ⟨e, he, same⟩ | x | x
      · by_cases own : k = key
        · exact Or.inl ⟨_, here, own.symm⟩
        · exact Or.inl ⟨e, by simp [he, same, own], same⟩
      · exact Or.inr (Or.inl x)
      · exact Or.inr (Or.inr x)

theorem ended_keeps {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped) {m : Memory}
    (h : Good b m) (key : Key) (size : Option Nat) (resumable : Bool) :
    Good b (m.ended b key size resumable) ∧ Seen (m.ended b key size resumable) key.id ∧
      (resumable = true → Safe (m.ended b key size resumable) key) ∧
        (∀ id, Seen m id → Seen (m.ended b key size resumable) id) ∧
          ∀ k, k ≠ key ∨ resumable = true → Safe m k → Safe (m.ended b key size resumable) k := by
  cases size with
  | some size =>
    have ⟨good, seen, own, others, safe⟩ := keep_keeps room positive h key size resumable
    exact ⟨good, seen, fun r => (own r).1, others, safe⟩
  | none =>
    have ⟨fits, kept, seen, own, others, safe⟩ := drop_keeps positive h.toFits key resumable
    refine ⟨⟨fits, ?_, ?_⟩, seen, own, others, safe⟩
    · simp only [Memory.ended]; rw [kept]; exact h.kept
    · simp only [Memory.ended]; rw [kept]; exact h.bytes

theorem safe_never_runs {b : Bounds} {m : Memory} (h : Good b m) {key : Key} (s : Safe m key)
    (runs : Bool) : m.repeated key runs ≠ .fresh := by
  simp only [Memory.repeated]
  rcases s with ⟨e, he, same⟩ | x | x
  · have : m.kept.any (fun e => e.1 = key) = true := by
      simp only [List.any_eq_true, decide_eq_true_eq]; exact ⟨e, he, same⟩
    rw [ite_eq_left this]; simp
  · split
    · simp
    · simp
  · have := inside_of_covers h.apart x
    (repeat' split) <;> simp_all

theorem seen_is_reported {m : Memory} {id : Nat} (s : Seen m id) (runs : Bool) :
    m.resumed id runs ≠ .fresh := by
  simp only [Memory.resumed]
  split
  · simp
  · simp
  · next none =>
    rcases s with ⟨e, he, hid⟩ | ⟨e, he, hid⟩ | x
    · have : e ∈ m.kept.filter (fun e => e.1.id = id) := by simp [he, hid]
      rw [none] at this; cases this
    · split
      · simp
      · simp
      · next out => have := List.find?_eq_none.1 out e he; simp [hid] at this
    · split
      · simp
      · simp
      · split
        · simp
        · simp

/-! ## Any history of a hand -/

inductive Event where
  /-- A request arrives. It runs when the memory has not seen it. -/
  | request (key : Key) (resumable : Bool)
  /-- A call ends and its reply has `size` bytes, or its connection ended before it had one. -/
  | done (key : Key) (size : Option Nat)
  /-- An ack frees the replies under these ids. -/
  | ack (ids : List Nat)

structure World where
  memory : Memory := {}
  /-- The calls that run, and whether each reserved its id. -/
  running : List (Key × Bool) := []
  /-- The resumable requests that ended and that no ack has named since. -/
  owed : List Key := []
  /-- Every request that ended and that no ack has named since. -/
  ran : List Key := []

def World.runs (w : World) (key : Key) : Bool := w.running.any fun e => e.1 = key

/-- A `resume` names no session, so any call under the id counts. -/
def World.runsId (w : World) (id : Nat) : Bool := w.running.any fun e => e.1.id = id

def World.starts (w : World) (key : Key) : Bool := w.memory.repeated key (w.runs key) = .fresh

def World.step (b : Bounds) (w : World) : Event → World
  | .request key resumable =>
    if w.starts key then { w with running := (key, resumable) :: w.running } else w
  | .done key size =>
    match w.running.find? (fun e => e.1 = key) with
    | none => w
    | some (_, resumable) =>
      { memory := w.memory.ended b key size resumable
        running := w.running.filter fun e => e.1 ≠ key
        owed := if resumable then key :: w.owed else w.owed
        ran := key :: w.ran }
  | .ack ids =>
    { w with
      memory := w.memory.acked ids
      owed := w.owed.filter fun k => k.id ∉ ids
      ran := w.ran.filter fun k => k.id ∉ ids }

structure Honest (b : Bounds) (w : World) : Prop where
  good : Good b w.memory
  /-- A request that reserved its id never runs again. -/
  safe : ∀ k ∈ w.owed, Safe w.memory k
  /-- A call that runs has not ended before. -/
  apart : ∀ e ∈ w.running, e.1 ∉ w.owed
  /-- No request that ran reads as never received. -/
  seen : ∀ k ∈ w.ran, Seen w.memory k.id

theorem honest_start (b : Bounds) : Honest b {} := by
  refine ⟨⟨⟨by simp, by simp, trivial⟩, by simp, by simp⟩, ?_, ?_, ?_⟩ <;> intro _ h <;> cases h

theorem honest_step {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped) {w : World}
    (h : Honest b w) (e : Event) : Honest b (w.step b e) := by
  cases e with
  | request key resumable =>
    simp only [World.step]
    split
    · next fresh =>
      refine ⟨h.good, h.safe, ?_, h.seen⟩
      intro e he
      rcases List.mem_cons.1 he with rfl | he
      · intro owed
        exact safe_never_runs h.good (h.safe _ owed) _ (by simpa [World.starts] using fresh)
      · exact h.apart e he
    · exact h
  | done key size =>
    simp only [World.step]
    split
    · exact h
    · next k resumable found =>
      have here := List.mem_of_find?_eq_some found
      have same : k = key := by simpa using List.find?_some found
      subst same
      have out := h.apart _ here
      have ⟨good, seen, own, others, safe⟩ := ended_keeps room positive h.good k size resumable
      refine ⟨good, ?_, ?_, ?_⟩
      · intro x hx
        cases resumable with
        | false =>
          simp only [Bool.false_eq_true, ite_false] at hx
          exact safe x (Or.inl fun e => out (by simp only; rw [← e]; exact hx)) (h.safe x hx)
        | true =>
          simp only [ite_true] at hx
          rcases List.mem_cons.1 hx with rfl | hx
          · exact own rfl
          · exact safe x (Or.inr rfl) (h.safe x hx)
      · intro e he
        have ⟨he, ne⟩ := List.mem_filter.1 he
        have ne : e.1 ≠ k := by simpa using ne
        have := h.apart e he
        cases resumable <;> simp [ne, this]
      · intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · exact seen
        · exact others _ (h.seen x hx)
  | ack ids =>
    have len := List.length_filter_le (fun e : Key × Nat => decide (e.1.id ∉ ids)) w.memory.kept
    have less : ∀ (p : Key × Nat → Bool) es, bytes (es.filter p) ≤ bytes es := by
      intro p es
      induction es with
      | nil => exact Nat.le_refl _
      | cons e es ih =>
        simp only [bytes] at ih
        simp only [List.filter]
        split <;> simp only [bytes, List.map_cons, List.sum_cons] <;> omega
    refine ⟨⟨⟨h.good.dropped, h.good.expired, h.good.apart⟩, ?_, ?_⟩, ?_, ?_, ?_⟩
    · have := h.good.kept; simp only [World.step, Memory.acked]; omega
    · have := less (fun e => decide (e.1.id ∉ ids)) w.memory.kept
      have := h.good.bytes
      simp only [World.step, Memory.acked]; omega
    · intro k hk
      have ⟨hk, out⟩ := List.mem_filter.1 hk
      rcases h.safe k hk with ⟨e, he, same⟩ | x | x
      · exact Or.inl ⟨e, List.mem_filter.2 ⟨he, by rw [same]; exact out⟩, same⟩
      · exact Or.inr (Or.inl x)
      · exact Or.inr (Or.inr x)
    · intro e he owed
      exact h.apart e he (List.mem_filter.1 owed).1
    · intro k hk
      have ⟨hk, out⟩ := List.mem_filter.1 hk
      rcases h.seen k hk with ⟨e, he, same⟩ | x | x
      · exact Or.inl ⟨e, List.mem_filter.2 ⟨he, by simp only [same]; exact out⟩, same⟩
      · exact Or.inr (Or.inl x)
      · exact Or.inr (Or.inr x)

def World.run (b : Bounds) (w : World) (es : List Event) : World := es.foldl (World.step b) w

theorem honest_run {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped) (es : List Event)
    {w : World} (h : Honest b w) : Honest b (w.run b es) := by
  induction es generalizing w with
  | nil => exact h
  | cons e es ih => exact ih (honest_step room positive h e)

/-- H3 on the hand's side: a `resume` of a request that ran, however long ago, whatever its
session, and with any bounds, never answers `NOT_RECEIVED`. -/
theorem resume_is_honest {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped)
    (es : List Event) :
    let w := ({} : World).run b es
    (∀ k ∈ w.ran, w.memory.resumed k.id (w.runsId k.id) ≠ .fresh) ∧
      ∀ e ∈ w.running, w.memory.resumed e.1.id (w.runsId e.1.id) ≠ .fresh := by
  have h := honest_run room positive es (honest_start b)
  refine ⟨fun k hk => seen_is_reported (h.seen k hk) _, ?_⟩
  intro e he
  have runs : (({} : World).run b es).runsId e.1.id = true := by
    simp only [World.runsId, List.any_eq_true, decide_eq_true_eq]; exact ⟨e, he, rfl⟩
  rw [runs]
  simp only [Memory.resumed]
  (repeat' split) <;> simp_all

/-- The bounds hold after every history. -/
theorem memory_is_bounded {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped)
    (es : List Event) :
    let m := (({} : World).run b es).memory
    m.kept.length ≤ b.kept ∧ m.dropped.length ≤ b.dropped ∧ m.expired.length ≤ b.dropped ∧
      (m.kept.length ≤ 1 ∨ bytes m.kept ≤ b.bytes) :=
  have h := (honest_run room positive es (honest_start b)).good
  ⟨h.kept, h.dropped, h.expired, h.bytes⟩

/-- How often `key` starts in `es`. -/
def startsOf (b : Bounds) (key : Key) (w : World) : List Event → Nat
  | [] => 0
  | e :: es =>
    (match e with
      | .request k _ => if k = key ∧ w.starts k = true then 1 else 0
      | _ => 0) + startsOf b key (w.step b e) es

/-- The events name `key` only in resumable requests, and no ack names its id. -/
def Unacked (key : Key) (es : List Event) : Prop :=
  ∀ e ∈ es, match e with
    | .request k resumable => k = key → resumable = true
    | .ack ids => key.id ∉ ids
    | .done _ _ => True

theorem tracked_never_starts {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped)
    {key : Key} (es : List Event) {w : World} (h : Honest b w) (quiet : Unacked key es)
    (track : (key, true) ∈ w.running ∧ (∀ r, (key, r) ∈ w.running → r = true) ∨ key ∈ w.owed) :
    startsOf b key w es = 0 := by
  induction es generalizing w with
  | nil => rfl
  | cons e es ih =>
    have next := honest_step room positive h e
    have rest : Unacked key es := fun x hx => quiet x (List.mem_cons_of_mem _ hx)
    have now := quiet e List.mem_cons_self
    have refused : w.starts key = false := by
      have : w.memory.repeated key (w.runs key) ≠ .fresh := by
        rcases track with ⟨here, _⟩ | owed
        · have runs : w.runs key = true := by
            simp only [World.runs, List.any_eq_true, decide_eq_true_eq]; exact ⟨_, here, rfl⟩
          rw [runs]; simp only [Memory.repeated, ite_true]
          split
          · simp
          · split <;> simp
        · exact safe_never_runs h.good (h.safe _ owed) _
      simpa [World.starts] using this
    have zero : (match e with
        | .request k _ => if k = key ∧ w.starts k = true then 1 else 0
        | _ => 0) = 0 := by
      cases e with
      | request k r =>
        simp only
        by_cases same : k = key
        · subst same; simp [refused]
        · simp [same]
      | done k size => rfl
      | ack ids => rfl
    simp only [startsOf]
    rw [zero, Nat.zero_add]
    refine ih next rest ?_
    cases e with
    | request k r =>
      simp only [World.step]
      split
      · next fresh =>
        have ne : k ≠ key := by intro c; subst c; rw [refused] at fresh; cases fresh
        rcases track with ⟨here, all⟩ | owed
        · left
          refine ⟨List.mem_cons_of_mem _ here, ?_⟩
          intro r' hr
          rcases List.mem_cons.1 hr with c | hr
          · injection c with c _; exact absurd c.symm ne
          · exact all r' hr
        · exact Or.inr owed
      · exact track
    | done k size =>
      simp only [World.step]
      split
      · exact track
      · next k' r found =>
        have here' := List.mem_of_find?_eq_some found
        have same : k' = k := by simpa using List.find?_some found
        subst same
        rcases track with ⟨here, all⟩ | owed
        · by_cases own : k' = key
          · subst own
            rw [all r here']
            exact Or.inr (by simp)
          · left
            refine ⟨by simp [here]; exact fun c => own c.symm, ?_⟩
            intro r' hr
            exact all r' (List.mem_filter.1 hr).1
        · right; cases r <;> simp [owed]
    | ack ids =>
      simp only [World.step]
      rcases track with t | owed
      · exact Or.inl t
      · exact Or.inr (by simp only at now; simp [owed, now])

/-- H2 on the hand's side: whatever else a hand runs, keeps, drops and forgets, a request that asks
for its reply to be kept runs at most once until an ack names it. -/
theorem runs_once {b : Bounds} (room : 0 < b.kept) (positive : 0 < b.dropped) (key : Key)
    (before es : List Event) (quiet : Unacked key es)
    (new : ∀ r, (key, r) ∉ (({} : World).run b before).running) :
    startsOf b key (({} : World).run b before) es ≤ 1 := by
  have h := honest_run room positive before (honest_start b)
  generalize ({} : World).run b before = w at h new
  induction es generalizing w with
  | nil => simp [startsOf]
  | cons e es ih =>
    have next := honest_step room positive h e
    have rest : Unacked key es := fun x hx => quiet x (List.mem_cons_of_mem _ hx)
    have now := quiet e List.mem_cons_self
    simp only [startsOf]
    cases e with
    | request k r =>
      simp only at now ⊢
      by_cases own : k = key ∧ w.starts k = true
      · obtain ⟨same, fresh⟩ := own
        subst same
        have := now rfl; subst this
        have := tracked_never_starts room positive es next rest (Or.inl (by
          simp only [World.step, fresh, ite_true]
          refine ⟨by simp, ?_⟩
          intro r hr
          rcases List.mem_cons.1 hr with c | hr
          · injection c
          · exact absurd hr (new r)))
        rw [this]; split <;> omega
      · rw [ite_eq_right own, Nat.zero_add]
        refine ih rest _ next ?_
        intro r' hr
        simp only [World.step] at hr
        split at hr
        · next fresh =>
          rcases List.mem_cons.1 hr with c | hr
          · injection c with c _; exact own ⟨c.symm, fresh⟩
          · exact new r' hr
        · exact new r' hr
    | done k size =>
      simp only [Nat.zero_add]
      refine ih rest _ next ?_
      intro r hr
      simp only [World.step] at hr
      split at hr
      · exact new r hr
      · exact new r (List.mem_filter.1 hr).1
    | ack ids =>
      simp only [Nat.zero_add]
      exact ih rest _ next new

/-! ## The executable model

`lean --run Memory.lean CASES` reads one case per line: the three bounds, then the events. It
prints each answer and the memory after each event, and `tests/labs/memory_model_lab.zig` compares
them with the hand's. -/

def last {α : Type} [Repr α] (x : α) : String := (reprStr x).splitOn "." |>.getLast!

def renderKey (k : Key) : String := s!"{k.session}/{k.id}"

def renderMemory (m : Memory) : String :=
  let kept := String.join (m.kept.map fun e => s!" {renderKey e.1}={e.2}")
  let dropped := String.join (m.dropped.map fun e => s!" {renderKey e.1}{if e.2 then "+" else "-"}")
  let expired := String.join (m.expired.map fun r => s!" {r.1}..{r.2}")
  s!"[{kept}|{dropped}| {m.forgotten}|{expired}]"

def answerEvent (b : Bounds) (w : World) (token : String) : Option (World × String) := do
  let parts := token.splitOn ","
  let nat (i : Nat) : Option Nat := (parts[i]?).bind String.toNat?
  match parts[0]? with
  | some "request" =>
    let key : Key := ⟨← nat 1, ← nat 2⟩
    return (w.step b (.request key ((← nat 3) = 1)), last (w.memory.repeated key (w.runs key)))
  | some "done" => return (w.step b (.done ⟨← nat 1, ← nat 2⟩ (some (← nat 3))), "done")
  | some "lost" => return (w.step b (.done ⟨← nat 1, ← nat 2⟩ none), "lost")
  | some "ack" => return (w.step b (.ack ((parts.drop 1).filterMap String.toNat?)), "ack")
  | some "resume" =>
    let id ← nat 1
    return (w, last (w.memory.resumed id (w.runsId id)))
  | _ => none

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let [kept, dropped, bytes] := (tokens.take 3).filterMap String.toNat? | return "bad bounds"
  let b : Bounds := { kept, dropped, bytes }
  let mut w : World := {}
  let mut out := ""
  for token in tokens.drop 3 do
    let some (next, text) := answerEvent b w token | return s!"bad event {token}"
    w := next
    out := out ++ text ++ renderMemory w.memory ++ ";"
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Memory.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
