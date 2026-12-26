/-
A device's side of a shared session, for every number of inputs, every log and every order in which
rows arrive. `Follow.tla` model-checks the laws with at most three inputs.

`step` is `step` of `src/core/follow.zig`, rule for rule, and `tests/labs/follow_model_lab.zig`
compares the two. The proofs speak about one device and what it reads. The brain, the store and the
fallback are in the TLA+ model.
-/

structure Entry where
  id : Nat
  fresh : Bool := true
  admitting : Bool := false
  sending : Bool := false
  sent : Option Nat := none
  admitted : Bool := false
  shown : Bool := false

structure State where
  limit : Nat := 64
  holding : Bool := false
  copied : Nat := 0
  entries : List Entry := []

inductive Status where
  | queued | claimed | admitted | refused
  deriving DecidableEq

inductive Event where
  | submit (id : Nat)
  | restore (id : Nat) (fresh : Bool)
  | lease (holding : Bool)
  | next (unclaimed limit : Nat) (live cut current : Bool)
  | sent (id seq : Nat)
  | direct (id : Nat)
  | denied (id : Nat)
  | withdraw (id : Nat)
  | message (seq : Nat) (status : Status) (ended : Bool)
  | shown (id : Nat)
  | dropped (id : Nat)
  | rows (first count : Nat)
  | copied (length : Nat)

inductive Plan where
  | none
  | keep (id : Nat)
  | pending_full
  | send (id : Nat)
  | admit (id : Nat)
  | wake
  | drop (id : Nat)
  | refuse (id : Nat)
  | copy (skip : Nat)
  | read (position : Nat)
  deriving DecidableEq

/-- The most inputs that a device keeps, whatever its `limit`. -/
def maxPending : Nat := 64

def State.find (s : State) (id : Nat) : Option Entry := s.entries.find? (·.id = id)

def State.update (s : State) (id : Nat) (f : Entry → Entry) : State :=
  { s with entries := s.entries.map (fun e => if e.id = id then f e else e) }

def State.remove (s : State) (id : Nat) : State :=
  { s with entries := s.entries.filter (·.id ≠ id) }

/-- The oldest input that the journal is not known to hold. -/
def State.oldest (s : State) : Option Entry := s.entries.find? (!·.admitted)

/-- What a device that sends nothing asks for. -/
def rest (s : State) (waits live cut current : Bool) : State × Plan :=
  if s.holding || live then (s, .none)
  else if cut then (s, .wake)
  else if waits && current then (s, .wake) else (s, .none)

def next (s : State) (unclaimed limit : Nat) (live cut current : Bool) : State × Plan :=
  match s.oldest with
  | none => rest s false live cut current
  | some e =>
    if e.sent ≠ none then rest s true live cut current
    -- An append before this step had no answer, so it may still land.
    else if s.holding then
      (s.update e.id (fun e => { e with fresh := e.fresh && !e.sending, admitting := true }),
        .admit e.id)
    else if unclaimed < limit then
      (s.update e.id (fun e => { e with fresh := e.fresh && !e.sending, sending := true }),
        .send e.id)
    else
      rest (s.update e.id (fun e => { e with fresh := e.fresh && !e.sending })) true live cut current

def heard (s : State) (seq : Nat) (status : Status) (ended : Bool) : State × Plan :=
  match s.entries.find? (fun e => e.sent = some seq && !e.admitted) with
  | none => (s, .none)
  | some e =>
    match status with
    | .queued => (s, .none)
    | .claimed => (if ended then s.update e.id ({ · with sent := none }) else s, .none)
    | .admitted =>
      (s.update e.id ({ · with admitted := true }), if e.shown then .drop e.id else .none)
    | .refused => (s.remove e.id, .refuse e.id)

def step (s : State) : Event → State × Plan
  | .submit id =>
    if s.limit ≤ s.entries.length then (s, .pending_full)
    else ({ s with entries := s.entries ++ [{ id }] }, .keep id)
  | .restore id fresh =>
    if maxPending ≤ s.entries.length then (s, .pending_full)
    else ({ s with entries := s.entries ++ [{ id, fresh }] }, .none)
  | .lease holding =>
    let stop (e : Entry) : Entry := { e with fresh := e.fresh && !e.admitting, admitting := false }
    ({ s with
        holding
        entries := if s.holding && !holding then s.entries.map stop else s.entries }, .none)
  | .next unclaimed limit live cut current => next s unclaimed limit live cut current
  | .sent id seq =>
    match s.find id with
    | none => (s, .none)
    | some e =>
      if !e.sending then (s, .none)
      else (s.update id ({ · with sending := false, fresh := false, sent := some seq }), .none)
  | .direct id =>
    match s.find id with
    | none => (s, .none)
    | some e =>
      (s.update id ({ · with admitted := true, admitting := false, fresh := false }),
        if e.shown then .drop id else .none)
  | .denied id =>
    match s.find id with
    | none => (s, .none)
    | some e => if !e.fresh then (s, .none) else (s.remove id, .refuse id)
  | .withdraw id =>
    match s.find id with
    | none => (s, .none)
    | some e =>
      if !(e.fresh && !e.sending && !e.admitting) then (s, .none) else (s.remove id, .refuse id)
  | .message seq status ended => heard s seq status ended
  | .shown id =>
    match s.find id with
    | none => (s, .none)
    | some e => (s.update id ({ · with shown := true }), if e.admitted then .drop id else .none)
  | .dropped id =>
    match s.find id with
    | none => (s, .none)
    | some e => (if e.admitted && e.shown then s.remove id else s, .none)
  | .rows first count =>
    if s.copied < first then (s, .read s.copied)
    else if s.copied - first < count then (s, .copy (s.copied - first)) else (s, .none)
  | .copied length => ({ s with copied := max s.copied length }, .none)

/-! ## Order: inputs ascend, and the oldest one that is not admitted leaves next -/

def Ascends (s : State) : Prop := (s.entries.map (·.id)).Pairwise (· < ·)

/-- What the device's store guarantees: a new input's id is past every earlier one's. -/
def Event.grows (s : State) : Event → Prop
  | .submit id | .restore id _ => ∀ e ∈ s.entries, e.id < id
  | _ => True

theorem ids_update (s : State) (id : Nat) (f : Entry → Entry) (h : ∀ e, (f e).id = e.id) :
    (s.update id f).entries.map (·.id) = s.entries.map (·.id) := by
  simp only [State.update, List.map_map]
  apply List.map_congr_left
  intro e _
  simp only [Function.comp]
  split <;> simp [h]

theorem ascends_update (s : State) (id : Nat) (f : Entry → Entry) (h : ∀ e, (f e).id = e.id)
    (a : Ascends s) : Ascends (s.update id f) := by
  unfold Ascends; rw [ids_update s id f h]; exact a

theorem ascends_remove (s : State) (id : Nat) (a : Ascends s) : Ascends (s.remove id) :=
  a.sublist (List.Sublist.map _ List.filter_sublist)

theorem ascends_push (s : State) (e : Entry) (a : Ascends s) (h : ∀ x ∈ s.entries, x.id < e.id) :
    ((s.entries ++ [e]).map (·.id)).Pairwise (· < ·) := by
  rw [List.map_append, List.pairwise_append]
  refine ⟨a, by simp, ?_⟩
  intro x m y k
  obtain ⟨z, zm, rfl⟩ := List.mem_map.mp m
  simp at k; subst k
  exact h z zm

theorem rest_state (s : State) (a b c d : Bool) : (rest s a b c d).1 = s := by
  unfold rest; (repeat' split) <;> rfl

@[simp] theorem rest_moves (s : State) (a b c d : Bool) (id : Nat) :
    ((rest s a b c d).2 = .send id ↔ False) ∧ ((rest s a b c d).2 = .admit id ↔ False) ∧
      ((rest s a b c d).2 = .drop id ↔ False) ∧ ((rest s a b c d).2 = .refuse id ↔ False) := by
  unfold rest; (repeat' split) <;> simp

theorem ascends_step (s : State) (e : Event) (a : Ascends s) (g : e.grows s) :
    Ascends (step s e).1 := by
  cases e with
  | submit id => simp only [step]; split; exact a; exact ascends_push s { id } a g
  | restore id fresh =>
    simp only [step]; split; exact a; exact ascends_push s { id, fresh } a g
  | lease holding =>
    simp only [step, Ascends]
    split
    · rw [List.map_map]; exact a
    · exact a
  | next unclaimed limit live cut current =>
    simp only [step, next]
    (repeat' split) <;> first
      | (rw [rest_state]; exact a)
      | (rw [rest_state]; exact ascends_update _ _ _ (fun _ => rfl) a)
      | exact ascends_update _ _ _ (fun _ => rfl) a
  | message seq status ended =>
    simp only [step, heard]
    (repeat' split) <;> first
      | exact a
      | exact ascends_update _ _ _ (fun _ => rfl) a
      | exact ascends_remove _ _ a
  | _ =>
    simp only [step]
    (repeat' split) <;> first
      | exact a
      | exact ascends_update _ _ _ (fun _ => rfl) a
      | exact ascends_remove _ _ a

theorem oldest_first (entries : List Entry) (e : Entry)
    (a : (entries.map (·.id)).Pairwise (· < ·)) (h : entries.find? (!·.admitted) = some e) :
    e ∈ entries ∧ e.admitted = false ∧ ∀ x ∈ entries, x.id < e.id → x.admitted = true := by
  induction entries with
  | nil => simp at h
  | cons first others ih =>
    simp only [List.map_cons, List.pairwise_cons] at a
    simp only [List.find?_cons] at h
    split at h
    · next open_ =>
      cases h
      refine ⟨List.mem_cons_self, by simpa using open_, ?_⟩
      intro x m lt
      rcases List.mem_cons.mp m with rfl | m
      · omega
      · have := a.1 x.id (List.mem_map_of_mem m); omega
    · next closed =>
      obtain ⟨m, no, earlier⟩ := ih a.2 h
      refine ⟨List.mem_cons_of_mem _ m, no, ?_⟩
      intro x k lt
      rcases List.mem_cons.mp k with rfl | k
      · simpa using closed
      · exact earlier x k lt

theorem rest_plan (s : State) (a b c d : Bool) :
    (rest s a b c d).2 = .none ∨ (rest s a b c d).2 = .wake := by
  unfold rest; (repeat' split) <;> simp

/-- F3 for any number of inputs: an input leaves only once the journal is known to hold every input
that the user sent before it, and none of its own messages is on its way. -/
theorem leaves_in_order (s : State) (e : Event) (id : Nat) (a : Ascends s)
    (h : (step s e).2 = .send id ∨ (step s e).2 = .admit id) :
    ∃ x ∈ s.entries, x.id = id ∧ x.admitted = false ∧ x.sent = none ∧
      ∀ y ∈ s.entries, y.id < id → y.admitted = true := by
  cases e with
  | next unclaimed limit live cut current =>
    simp only [step, next] at h
    split at h
    · rcases rest_plan s false live cut current with r | r <;> simp [r] at h
    · next x found =>
      obtain ⟨m, no, earlier⟩ := oldest_first _ _ a found
      have use : x.id = id → x.sent = none → ∃ x ∈ s.entries, x.id = id ∧ x.admitted = false ∧
          x.sent = none ∧ ∀ y ∈ s.entries, y.id < id → y.admitted = true :=
        fun same nothing => ⟨x, m, same, no, nothing, by rw [← same]; exact earlier⟩
      (repeat' split at h) <;> first
        | (simp at h; done)
        | (simp at h; exact use h (by simp_all))
  | message seq status ended =>
    simp only [step, heard] at h
    (repeat' split at h) <;> simp_all
  | _ => simp only [step] at h; (repeat' split at h) <;> simp_all

/-! ## Two facts before an input leaves the list as done -/

theorem find_id (s : State) (id : Nat) (e : Entry) (h : s.find id = some e) :
    e ∈ s.entries ∧ e.id = id :=
  ⟨List.mem_of_find?_eq_some h, by simpa using List.find?_some h⟩

/-- F4 and F5: a device plans to drop an input only if one fact is known and this event brings
the other. -/
theorem drops_with_both (s : State) (e : Event) (id : Nat) (h : (step s e).2 = .drop id) :
    ∃ x ∈ s.entries, x.id = id ∧
      ((x.shown = true ∧ (e = .direct id ∨
          ∃ seq ended, e = .message seq .admitted ended ∧ x.sent = some seq)) ∨
        (x.admitted = true ∧ e = .shown id)) := by
  cases e with
  | next unclaimed limit live cut current =>
    simp only [step, next] at h
    (repeat' split at h) <;> first
      | (simp at h; done)
      | (rename_i r; rcases rest_plan s _ live cut current with q | q <;> simp [q] at h; done)
      | (rcases rest_plan s false live cut current with q | q <;> simp [q] at h; done)
  | message seq status ended =>
    simp only [step, heard] at h
    split at h
    · simp at h
    · next x found =>
      have mem := List.mem_of_find?_eq_some found
      have facts := List.find?_some found
      simp only [Bool.and_eq_true, decide_eq_true_eq] at facts
      cases status <;> simp only at h
      · simp at h
      · simp at h
      · split at h
        · next shown =>
          simp at h
          exact ⟨x, mem, h, Or.inl ⟨shown, Or.inr ⟨seq, ended, rfl, facts.1⟩⟩⟩
        · simp at h
      · simp at h
  | direct n =>
    simp only [step] at h
    split at h
    · simp at h
    · next x found =>
      obtain ⟨mem, same⟩ := find_id s n x found
      split at h
      · next shown => simp at h; subst h; exact ⟨x, mem, same, Or.inl ⟨shown, Or.inl rfl⟩⟩
      · simp at h
  | shown n =>
    simp only [step] at h
    split at h
    · simp at h
    · next x found =>
      obtain ⟨mem, same⟩ := find_id s n x found
      split at h
      · next admitted => simp at h; subst h; exact ⟨x, mem, same, Or.inr ⟨admitted, rfl⟩⟩
      · simp at h
  | _ => simp only [step] at h; (repeat' split at h) <;> simp_all

/-- An update loses no input. -/
theorem absurd_update {s : State} {id n : Nat} {f : Entry → Entry} {p : Prop}
    (m : n ∈ s.entries.map (·.id)) (out : n ∉ (s.update id f).entries.map (·.id))
    (h : ∀ e, (f e).id = e.id) : p := by
  rw [ids_update s id f h] at out; exact absurd m out

theorem mem_ids_remove (s : State) (id n : Nat) (m : n ∈ s.entries.map (·.id))
    (out : n ∉ (s.remove id).entries.map (·.id)) : n = id := by
  obtain ⟨x, k, rfl⟩ := List.mem_map.mp m
  refine Decidable.byContradiction (fun ne => out ?_)
  exact List.mem_map_of_mem (List.mem_filter.mpr ⟨k, by simpa using ne⟩)

/-- F1's safety half, F4, F5 and F7: an input leaves the list only as done, with both facts, or with
a refusal that the device reports. No other event forgets one. -/
theorem leaves_done_or_refused (s : State) (e : Event) (id : Nat)
    (m : id ∈ s.entries.map (·.id)) (out : id ∉ (step s e).1.entries.map (·.id)) :
    (step s e).2 = .refuse id ∨
      (e = .dropped id ∧ ∃ x ∈ s.entries, x.id = id ∧ x.admitted = true ∧ x.shown = true) := by
  cases e with
  | submit n => simp only [step] at out; split at out <;> simp_all
  | restore n fresh => simp only [step] at out; split at out <;> simp_all
  | lease holding =>
    simp only [step] at out
    split at out
    · rw [List.map_map] at out; exact absurd m out
    · exact absurd m out
  | next unclaimed limit live cut current =>
    simp only [step, next] at out
    (repeat' split at out) <;> first
      | (rw [rest_state] at out; exact absurd m out)
      | (rw [rest_state] at out; exact absurd_update m out (fun _ => rfl))
      | exact absurd_update m out (fun _ => rfl)
  | message seq status ended =>
    simp only [step, heard] at *
    split at out
    · exact absurd m out
    · next x found =>
      cases status <;> simp only at *
      · exact absurd m out
      · split at out
        · exact absurd_update m out (fun _ => rfl)
        · exact absurd m out
      · exact absurd_update m out (fun _ => rfl)
      · left; rw [mem_ids_remove s x.id id m out]
  | denied n | withdraw n =>
    simp only [step] at *
    split at out
    · exact absurd m out
    · split at out
      · exact absurd m out
      · next stale => left; simp only [stale]; rw [mem_ids_remove s n id m out]; rfl
  | dropped n =>
    simp only [step] at *
    split at out
    · exact absurd m out
    · next x found =>
      obtain ⟨mem, same⟩ := find_id s n x found
      split at out
      · next both =>
        have := mem_ids_remove s n id m out
        subst this
        simp at both
        exact Or.inr ⟨rfl, x, mem, same, both⟩
      · exact absurd m out
  | rows first count => simp only [step] at out; (repeat' split at out) <;> exact absurd m out
  | copied length => exact absurd m out
  | _ =>
    simp only [step] at out
    (repeat' split at out) <;> first
      | exact absurd m out
      | exact absurd_update m out (fun _ => rfl)

/-! ## F7: what a refusal needs -/

/-- A device reports a refusal in three cases: no attempt of any of its processes can have worked,
the user took the input back before any attempt began, or the brain refused the message that is on
its way now. -/
theorem refuses_with_cause (s : State) (e : Event) (id : Nat) (h : (step s e).2 = .refuse id) :
    ∃ x ∈ s.entries, x.id = id ∧
      ((e = .denied id ∧ x.fresh = true) ∨
        (e = .withdraw id ∧ x.fresh = true ∧ x.sending = false ∧ x.admitting = false) ∨
        ∃ seq ended, e = .message seq .refused ended ∧ x.sent = some seq ∧ x.admitted = false) := by
  cases e with
  | next unclaimed limit live cut current =>
    simp only [step, next] at h
    (repeat' split at h) <;> first
      | (simp at h; done)
      | (rcases rest_plan s false live cut current with q | q <;> simp [q] at h; done)
  | message seq status ended =>
    simp only [step, heard] at h
    split at h
    · simp at h
    · next x found =>
      have mem := List.mem_of_find?_eq_some found
      have facts := List.find?_some found
      simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at facts
      cases status <;> simp only at h
      · simp at h
      · simp at h
      · split at h <;> simp at h
      · simp at h; exact ⟨x, mem, h, Or.inr (Or.inr ⟨seq, ended, rfl, facts⟩)⟩
  | denied n =>
    simp only [step] at h
    split at h
    · simp at h
    · next x found =>
      obtain ⟨mem, same⟩ := find_id s n x found
      split at h
      · simp at h
      · next fresh => simp at h; subst h; exact ⟨x, mem, same, Or.inl ⟨rfl, by simpa using fresh⟩⟩
  | withdraw n =>
    simp only [step] at h
    split at h
    · simp at h
    · next x found =>
      obtain ⟨mem, same⟩ := find_id s n x found
      split at h
      · simp at h
      · next idle =>
        simp at h; subst h
        exact ⟨x, mem, same, Or.inr (Or.inl ⟨rfl, by simpa [and_assoc] using idle⟩)⟩
  | _ => simp only [step] at h; (repeat' split at h) <;> simp_all

/-- A device that looks for its next step while a message of its oldest input has no answer spends
that input's freshness, also when the device became the brain. No refusal ends it then. -/
theorem unanswered_stays (s : State) (unclaimed limit : Nat) (live cut current : Bool)
    (x : Entry) (found : s.oldest = some x) (none_heard : x.sent = none) (sent : x.sending = true)
    (only : ∀ y ∈ s.entries, y.id = x.id → y = x) :
    ∀ y ∈ (step s (.next unclaimed limit live cut current)).1.entries,
      y.id = x.id → y.fresh = false := by
  have marked : ∀ (f : Entry → Entry), (∀ e, (f e).id = e.id) → (f x).fresh = false →
      ∀ y ∈ (s.update x.id f).entries, y.id = x.id → y.fresh = false := by
    intro f same spent y k is
    obtain ⟨z, zm, rfl⟩ := List.mem_map.mp k
    split at is
    · next eq => simp only [eq, ite_true]; rw [only z zm eq]; exact spent
    · next ne => exact absurd is ne
  simp only [step, next, found, none_heard]
  (repeat' split) <;> first
    | exact absurd rfl ‹_›
    | (rw [rest_state]; exact marked _ (fun _ => rfl) (by simp [sent]))
    | exact marked _ (fun _ => rfl) (by simp [sent])

/-- An input that may have been sent once never counts as fresh again, whatever follows. `submit`
and `restore` name only new ids (`Event.grows`). -/
theorem never_fresh_again (s : State) (e : Event) (g : e.grows s) (x : Entry)
    (m : x ∈ s.entries) (tried : ∀ y ∈ s.entries, y.id = x.id → y.fresh = false) :
    ∀ y ∈ (step s e).1.entries, y.id = x.id → y.fresh = false := by
  have update : ∀ (id : Nat) (f : Entry → Entry), (∀ e, (f e).id = e.id) →
      (∀ e, e.fresh = false → (f e).fresh = false) →
      ∀ y ∈ (s.update id f).entries, y.id = x.id → y.fresh = false := by
    intro id f same keep y k is
    obtain ⟨z, zm, rfl⟩ := List.mem_map.mp k
    split at is
    · next eq => simp only [eq, ite_true]; exact keep z (tried z zm ((same z).symm.trans is))
    · next ne => simp only [ne, ite_false]; exact tried z zm is
  have remove : ∀ id, ∀ y ∈ (s.remove id).entries, y.id = x.id → y.fresh = false :=
    fun id y k is => tried y (List.mem_filter.mp k).1 is
  cases e with
  | submit id | restore id _ =>
    intro y k is
    simp only [step] at k
    split at k
    · exact tried y k is
    · rcases List.mem_append.mp k with k | k
      · exact tried y k is
      · simp at k; subst k; have := g x m; simp at is; omega
  | lease holding =>
    intro y k is
    simp only [step] at k
    split at k
    · obtain ⟨z, zm, rfl⟩ := List.mem_map.mp k
      simp [tried z zm is]
    · exact tried y k is
  | next unclaimed limit live cut current =>
    simp only [step, next]
    (repeat' split) <;> first
      | (rw [rest_state]; exact tried)
      | (rw [rest_state]; exact update _ _ (fun _ => rfl) (by simp_all))
      | exact update _ _ (fun _ => rfl) (by simp_all)
  | message seq status ended =>
    simp only [step, heard]
    (repeat' split) <;> first
      | exact tried
      | exact remove _
      | exact update _ _ (fun _ => rfl) (by simp_all)
  | _ =>
    simp only [step]
    (repeat' split) <;> first
      | exact tried
      | exact remove _
      | exact update _ _ (fun _ => rfl) (by simp_all)

/-! ## F1 and F8 -/

/-- F1: a message whose claimer's term ended leaves its input free to go again under its id. -/
theorem lost_goes_again (s : State) (seq : Nat) (x : Entry)
    (found : s.entries.find? (fun e => e.sent = some seq && !e.admitted) = some x) :
    ∀ y ∈ (step s (.message seq .claimed true)).1.entries, y.id = x.id → y.sent = none := by
  intro y m same
  simp only [step, heard, found, State.update, ite_true] at m
  obtain ⟨z, _, rfl⟩ := List.mem_map.mp m
  split at same <;> simp_all

/-- F9: a device that holds no lease and has nothing to send asks for the fallback after a cut. -/
theorem wakes_after_cut (s : State) (unclaimed limit : Nat) (current : Bool)
    (follows : s.holding = false) (quiet : s.oldest = none) :
    (step s (.next unclaimed limit false true current)).2 = .wake := by
  simp [step, next, quiet, rest, follows]

theorem length_update (s : State) (id : Nat) (f : Entry → Entry) :
    (s.update id f).entries.length = s.entries.length := by simp [State.update]

theorem length_remove (s : State) (id : Nat) :
    (s.remove id).entries.length ≤ s.entries.length := List.length_filter_le _ _

/-- F8: the list never passes the limit, whatever happens. A restart restores only stored inputs. -/
theorem pending_bounded (s : State) (e : Event) (h : s.entries.length ≤ maxPending)
    (limit : s.limit ≤ maxPending) :
    (step s e).1.entries.length ≤ maxPending ∧ (step s e).1.limit = s.limit ∧
      (s.entries.length ≤ s.limit → (∀ id fresh, e ≠ .restore id fresh) →
        (step s e).1.entries.length ≤ s.limit) := by
  cases e with
  | next unclaimed limit live cut current =>
    simp only [step, next]
    (repeat' split) <;> first
      | (rw [rest_state]; exact ⟨h, by trivial, fun k _ => k⟩)
      | (rw [rest_state, length_update]; exact ⟨h, by trivial, fun k _ => k⟩)
      | exact ⟨by rw [length_update]; exact h, by trivial, fun k _ => by rw [length_update]; exact k⟩
  | message seq status ended =>
    simp only [step, heard]
    (repeat' split) <;> first
      | exact ⟨h, by trivial, fun k _ => k⟩
      | exact ⟨by rw [length_update]; exact h, by trivial, fun k _ => by rw [length_update]; exact k⟩
      | exact ⟨Nat.le_trans (length_remove _ _) h, by trivial,
          fun k _ => Nat.le_trans (length_remove _ _) k⟩
  | lease holding =>
    simp only [step]; split <;> simp_all
  | submit id => simp only [step]; split <;> simp_all <;> omega
  | restore id fresh => simp only [step]; split <;> simp_all <;> omega
  | _ =>
    simp only [step]
    (repeat' split) <;> first
      | exact ⟨h, by trivial, fun k _ => k⟩
      | exact ⟨by rw [length_update]; exact h, by trivial, fun k _ => by rw [length_update]; exact k⟩
      | exact ⟨Nat.le_trans (length_remove _ _) h, by trivial,
          fun k _ => Nat.le_trans (length_remove _ _) k⟩

/-! ## F6: the copy is a prefix of the log

The log only grows, so rows read at any moment are the rows that the final log has there. -/

/-- The host's part: it appends the planned rows to the copy and reports the new length. -/
def deliver {α : Type} (log : List α) (s : State × List α) (rows : Nat × Nat) : State × List α :=
  match (step s.1 (.rows rows.1 rows.2)).2 with
  | .copy skip =>
    ((step s.1 (.copied (rows.1 + rows.2))).1,
      s.2 ++ ((log.drop rows.1).take rows.2).drop skip)
  | _ => s

/-- F6 for every log and every order of deliveries, repeats and gaps: after rows that the log holds
arrive, the copy is still the log's first `copied` rows. -/
theorem copy_is_prefix {α : Type} (log : List α) (deliveries : List (Nat × Nat))
    (real : ∀ d ∈ deliveries, d.1 + d.2 ≤ log.length) (s : State × List α)
    (h : s.2 = log.take s.1.copied ∧ s.1.copied ≤ log.length) :
    (deliveries.foldl (deliver log) s).2 =
        log.take (deliveries.foldl (deliver log) s).1.copied ∧
      s.1.copied ≤ (deliveries.foldl (deliver log) s).1.copied := by
  induction deliveries generalizing s with
  | nil => exact ⟨h.1, Nat.le_refl _⟩
  | cons d ds ih =>
    have one : (deliver log s d).2 = log.take (deliver log s d).1.copied ∧
        (deliver log s d).1.copied ≤ log.length ∧ s.1.copied ≤ (deliver log s d).1.copied := by
      have fits := real d List.mem_cons_self
      unfold deliver
      simp only [step]
      by_cases gap : s.1.copied < d.1
      · simp only [gap, ite_true]; exact ⟨h.1, h.2, Nat.le_refl _⟩
      · by_cases fresh : s.1.copied - d.1 < d.2
        · simp only [gap, fresh, ite_true, ite_false]
          have grown : max s.1.copied (d.1 + d.2) = d.1 + d.2 := by omega
          rw [grown]
          refine ⟨?_, fits, by omega⟩
          rw [h.1, List.drop_take, List.drop_drop]
          have at_ : d.1 + (s.1.copied - d.1) = s.1.copied := by omega
          rw [at_]
          have split_ : d.1 + d.2 = s.1.copied + (d.2 - (s.1.copied - d.1)) := by omega
          rw [split_, List.take_add]
        · simp only [gap, fresh, ite_false]; exact ⟨h.1, h.2, Nat.le_refl _⟩
    have more := ih (fun d m => real d (List.mem_cons_of_mem _ m)) _ ⟨one.1, one.2.1⟩
    exact ⟨more.1, Nat.le_trans one.2.2 more.2⟩

/-! ## The executable model

`lean --run Follow.lean CASES` reads one case per line: the limit, then the events. It prints the
plan and the state after each event. -/

def Status.parse : String → Option Status
  | "q" => some .queued | "c" => some .claimed | "a" => some .admitted | "r" => some .refused
  | _ => none

def parseEvent (t : String) : Option Event := do
  match t.splitOn ":" with
  | ["submit", id] => return .submit (← id.toNat?)
  | ["restore", id, f] => return .restore (← id.toNat?) (f = "1")
  | ["lease", b] => return .lease (b = "1")
  | ["next", u, l, live, cut, current] =>
    return .next (← u.toNat?) (← l.toNat?) (live = "1") (cut = "1") (current = "1")
  | ["sent", id, seq] => return .sent (← id.toNat?) (← seq.toNat?)
  | ["direct", id] => return .direct (← id.toNat?)
  | ["denied", id] => return .denied (← id.toNat?)
  | ["withdraw", id] => return .withdraw (← id.toNat?)
  | ["message", seq, status, ended] =>
    return .message (← seq.toNat?) (← Status.parse status) (ended = "1")
  | ["shown", id] => return .shown (← id.toNat?)
  | ["dropped", id] => return .dropped (← id.toNat?)
  | ["rows", first, count] => return .rows (← first.toNat?) (← count.toNat?)
  | ["copied", n] => return .copied (← n.toNat?)
  | _ => none

def bit (b : Bool) : String := if b then "1" else "0"

def Plan.name : Plan → String
  | .none => "none" | .keep id => s!"keep{id}" | .pending_full => "pending_full"
  | .send id => s!"send{id}" | .admit id => s!"admit{id}" | .wake => "wake"
  | .drop id => s!"drop{id}" | .refuse id => s!"refuse{id}" | .copy n => s!"copy{n}"
  | .read n => s!"read{n}"

def Entry.render (e : Entry) : String :=
  let sent := (e.sent.map toString).getD "-"
  s!"[{e.id},{bit e.fresh}{bit e.admitting}{bit e.sending}{bit e.admitted}{bit e.shown},{sent}]"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some limit := (tokens[0]?).bind String.toNat? | return "bad limit"
  let mut s : State := { limit }
  let mut out := ""
  for t in tokens.drop 1 do
    let some e := parseEvent t | return s!"bad event {t}"
    let (now, plan) := step s e
    s := now
    let entries := String.join (s.entries.map Entry.render)
    out := out ++ s!"{plan.name},{bit s.holding},{s.copied}{entries} "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Follow.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
