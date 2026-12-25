/-!
# How the answers of several hooks become one outcome

An executable copy of `merge` in `src/core/hooks.zig`, and proofs for every number of answers in
every order. `tests/labs/hooks_model_lab.zig` compares the copy with the core.

A text is a number here, since the merge never reads one. The empty text is 0.
-/

inductive Decision where
  | proceed | allow | ask | deny
  deriving DecidableEq, Repr

/-- The order of strictness. -/
def Decision.rank : Decision → Nat
  | .proceed => 0
  | .allow => 1
  | .ask => 2
  | .deny => 3

theorem rank_inj {a b : Decision} (h : a.rank = b.rank) : a = b := by
  cases a <;> cases b <;> simp_all [Decision.rank]

inductive Event where
  | session | prompt | pre | post | stop
  deriving DecidableEq, Repr

/-- The top-level `decision` of an answer. -/
inductive Top where
  | absent | block | approve | other
  deriving DecidableEq, Repr

/-- `permissionDecision`. -/
inductive Permission where
  | absent | allow | ask | deny | other
  deriving DecidableEq, Repr

/-- `hookEventName`: absent, the event that was asked, or another. -/
inductive Named where
  | absent | same | other
  deriving DecidableEq, Repr

/-- `hookSpecificOutput`. `object` says whether `updatedInput` is a JSON object. -/
structure Specific where
  named : Named := .absent
  permission : Permission := .absent
  why : Option Nat := none
  input : Option Nat := none
  object : Bool := true
  output : Option Nat := none
  context : Option Nat := none
  deriving Repr

/-- One hook's answer. `ok` is false for a failed hook, whose bytes are no JSON object. -/
structure Answer where
  ok : Bool := true
  top : Top := .absent
  reason : Option Nat := none
  specific : Option Specific := none
  deriving Repr

/-- An answer with only the fields that its event accepts. -/
structure Normal where
  decision : Decision := .proceed
  reason : Nat := 0
  input : Option Nat := none
  output : Option Nat := none
  context : Option Nat := none
  deriving DecidableEq, Repr

structure Outcome where
  decision : Decision := .proceed
  reason : Nat := 0
  input : Option Nat := none
  output : Option Nat := none
  contexts : List Nat := []
  deriving DecidableEq, Repr

def denies : Event → Bool
  | .session => false
  | _ => true

def permits (e : Event) : Bool := e == .pre
def rewrites (e : Event) : Bool := e == .pre
def replaces (e : Event) : Bool := e == .post

def informs : Event → Bool
  | .stop => false
  | _ => true

/-- The decision and reason before `hookSpecificOutput`. -/
def topOf (e : Event) (a : Answer) : Normal :=
  let decision : Decision := match a.top with
    | .block => if denies e then .deny else .proceed
    | .approve => if permits e then .allow else .proceed
    | _ => .proceed
  { decision, reason := a.reason.getD 0 }

def normalize (e : Event) (a : Answer) : Option Normal :=
  if !a.ok then none else
  let n := topOf e a
  match a.specific with
  | none => some n
  | some s =>
    if s.named = .other then none else
    let n := if permits e && s.permission != .absent then
        { n with
          decision := match s.permission with
            | .allow => .allow
            | .ask => .ask
            | .deny => .deny
            | _ => n.decision
          reason := s.why.getD n.reason }
      else n
    some { n with
      input := if rewrites e && s.object then s.input else none
      output := if replaces e then s.output else none
      context := if informs e then s.context.filter (· != 0) else none }

/-- The strictest decision so far and its reason. An equal one later changes neither. -/
def strictest : List Normal → Decision × Nat → Decision × Nat
  | [], best => best
  | n :: rest, best =>
    strictest rest (if best.1.rank < n.decision.rank then (n.decision, n.reason) else best)

def fold (ns : List Normal) : Outcome :=
  let (decision, reason) := strictest ns (.proceed, 0)
  { decision, reason
    input := if decision = .deny then none else ns.findSome? (·.input)
    output := ns.findSome? (·.output)
    contexts := ns.filterMap (·.context) }

def merge (e : Event) (answers : List Answer) : Outcome :=
  fold (answers.filterMap (normalize e))

/-! ## The strictest decision wins -/

theorem strictest_ge (ns : List Normal) : ∀ best, best.1.rank ≤ (strictest ns best).1.rank := by
  induction ns with
  | nil => intro best; exact Nat.le_refl _
  | cons n rest ih =>
    intro best
    simp only [strictest]
    refine Nat.le_trans ?_ (ih _)
    split <;> simp_all <;> omega

theorem strictest_max (ns : List Normal) :
    ∀ best, ∀ n ∈ ns, n.decision.rank ≤ (strictest ns best).1.rank := by
  induction ns with
  | nil => intro _ _ h; cases h
  | cons m rest ih =>
    intro best n h
    simp only [strictest]
    cases h with
    | head => refine Nat.le_trans ?_ (strictest_ge rest _); split <;> simp_all
    | tail _ h => exact ih _ n h

/-- The decision comes with the reason of an answer that made it, or no answer decided. -/
theorem strictest_source (ns : List Normal) :
    ∀ best, strictest ns best = best ∨ ∃ n ∈ ns, strictest ns best = (n.decision, n.reason) := by
  induction ns with
  | nil => intro best; exact .inl rfl
  | cons m rest ih =>
    intro best
    simp only [strictest]
    split
    · rcases ih (m.decision, m.reason) with h | ⟨n, hn, h⟩
      · exact .inr ⟨m, List.mem_cons_self, h⟩
      · exact .inr ⟨n, List.mem_cons_of_mem _ hn, h⟩
    · rcases ih best with h | ⟨n, hn, h⟩
      · exact .inl h
      · exact .inr ⟨n, List.mem_cons_of_mem _ hn, h⟩

/-- No hook can loosen what another decided. -/
theorem decision_is_strictest (ns : List Normal) :
    ∀ n ∈ ns, n.decision.rank ≤ (fold ns).decision.rank :=
  strictest_max ns (.proceed, 0)

/-- A decision that nobody made never appears. -/
theorem decision_has_source (ns : List Normal) (h : (fold ns).decision ≠ .proceed) :
    ∃ n ∈ ns, (fold ns).decision = n.decision ∧ (fold ns).reason = n.reason := by
  rcases strictest_source ns (.proceed, 0) with s | ⟨n, hn, s⟩
  · exact absurd (by simp [fold, s]) h
  · exact ⟨n, hn, by simp [fold, s], by simp [fold, s]⟩

/-- Once the strictest answer is in, later ones change neither the decision nor its reason. -/
theorem strictest_stable (ns : List Normal) :
    ∀ best, (∀ n ∈ ns, n.decision.rank ≤ best.1.rank) → strictest ns best = best := by
  induction ns with
  | nil => intro _ _; rfl
  | cons m rest ih =>
    intro best h
    have hm := h m List.mem_cons_self
    simp only [strictest, Nat.not_lt.mpr hm, ite_false]
    exact ih best fun n hn => h n (List.mem_cons_of_mem _ hn)

theorem strictest_append (as bs : List Normal) :
    ∀ best, strictest (as ++ bs) best = strictest bs (strictest as best) := by
  induction as with
  | nil => intro _; rfl
  | cons m rest ih => intro best; simp only [List.cons_append, strictest]; exact ih _

/-- The reason is that of the first answer with the strictest decision. -/
theorem first_reason (before after : List Normal) (n : Normal) (h : n.decision ≠ .proceed)
    (hb : ∀ m ∈ before, m.decision.rank < n.decision.rank)
    (ha : ∀ m ∈ after, m.decision.rank ≤ n.decision.rank) :
    (fold (before ++ n :: after)).decision = n.decision ∧
      (fold (before ++ n :: after)).reason = n.reason := by
  have low : (strictest before (.proceed, 0)).1.rank < n.decision.rank := by
    rcases strictest_source before (.proceed, 0) with s | ⟨m, hm, s⟩
    · rw [s]
      have : n.decision.rank ≠ 0 := fun z => h (rank_inj z)
      exact Nat.pos_of_ne_zero this
    · rw [s]; exact hb m hm
  have s : strictest (before ++ n :: after) (.proceed, 0) = (n.decision, n.reason) := by
    rw [strictest_append]
    simp only [strictest, low, ite_true]
    exact strictest_stable after _ ha
  constructor <;> simp [fold, s]

/-- The order of the hooks can change a reason, never the decision. -/
theorem order_free (as bs : List Normal) (h : as.Perm bs) :
    (fold as).decision = (fold bs).decision := by
  have le (xs ys : List Normal) (p : xs.Perm ys) :
      (fold xs).decision.rank ≤ (fold ys).decision.rank := by
    by_cases z : (fold xs).decision = .proceed
    · rw [z]; exact Nat.zero_le _
    · obtain ⟨n, hn, d, _⟩ := decision_has_source xs z
      rw [d]; exact decision_is_strictest ys n (p.mem_iff.mp hn)
  exact rank_inj (Nat.le_antisymm (le as bs h) (le bs as h.symm))

/-! ## The other fields -/

/-- A denied call has no new input, so no host can run one. -/
theorem deny_has_no_input (ns : List Normal) (h : (fold ns).decision = .deny) :
    (fold ns).input = none := by
  simp only [fold] at h ⊢
  simp [h]

/-- The first input counts, whatever the answers after it say. -/
theorem first_input (before after : List Normal) (n : Normal) (i : Nat)
    (hd : (fold (before ++ n :: after)).decision ≠ .deny)
    (hb : ∀ m ∈ before, m.input = none) (hi : n.input = some i) :
    (fold (before ++ n :: after)).input = some i := by
  simp only [fold] at hd ⊢
  have none' : before.findSome? (·.input) = none := List.findSome?_eq_none_iff.mpr hb
  simp [hd, List.findSome?_append, none', hi]

theorem first_output (before after : List Normal) (n : Normal) (o : Nat)
    (hb : ∀ m ∈ before, m.output = none) (ho : n.output = some o) :
    (fold (before ++ n :: after)).output = some o := by
  have none' : before.findSome? (·.output) = none := List.findSome?_eq_none_iff.mpr hb
  simp [fold, List.findSome?_append, none', ho]

/-- Every context counts, in the host's order. -/
theorem every_context (as bs : List Normal) :
    (fold (as ++ bs)).contexts = (fold as).contexts ++ (fold bs).contexts := by
  simp [fold, List.filterMap_append]

/-! ## Failed hooks and events -/

/-- K7: a failed hook changes nothing, wherever it stands. -/
theorem failed_is_silent (e : Event) (before after : List Answer) (a : Answer)
    (h : a.ok = false) : merge e (before ++ a :: after) = merge e (before ++ after) := by
  simp [merge, List.filterMap_append, normalize, h]

/-- An answer for another event counts as a failed hook. -/
theorem other_event_is_silent (e : Event) (before after : List Answer) (a : Answer) (s : Specific)
    (hs : a.specific = some s) (h : s.named = .other) :
    merge e (before ++ a :: after) = merge e (before ++ after) := by
  have : normalize e a = none := by simp [normalize, hs, h]
  simp [merge, List.filterMap_append, this]

theorem normalize_decision (e : Event) (a : Answer) (n : Normal) (h : normalize e a = some n) :
    (e = .session → n.decision = .proceed) ∧
      (e ≠ .pre → n.decision = .proceed ∨ n.decision = .deny) := by
  unfold normalize at h
  split at h
  · cases h
  · split at h
    · cases h
      constructor <;> intro he <;> cases e <;> cases ht : a.top <;>
        simp_all [topOf, denies, permits]
    · split at h
      · cases h
      · cases h
        constructor <;> intro he <;> cases e <;> cases ht : a.top <;>
          simp_all [topOf, denies, permits]

theorem merged_decision (e : Event) (as : List Answer) (p : Decision → Prop) (h0 : p .proceed)
    (h : ∀ a n, normalize e a = some n → p n.decision) : p (merge e as).decision := by
  by_cases z : (merge e as).decision = .proceed
  · rw [z]; exact h0
  · obtain ⟨n, hn, d, _⟩ := decision_has_source _ z
    obtain ⟨a, _, ha⟩ := List.mem_filterMap.mp hn
    simp only [merge]
    rw [d]; exact h a n ha

/-- SessionStart hooks stop nothing. -/
theorem session_never_blocks (as : List Answer) : (merge .session as).decision = .proceed :=
  merged_decision .session as (· = .proceed) rfl fun a n h => (normalize_decision _ a n h).1 rfl

/-- Only PreToolUse hooks allow a call or ask for its permit. -/
theorem only_pre_permits (e : Event) (as : List Answer) (h : e ≠ .pre) :
    (merge e as).decision = .proceed ∨ (merge e as).decision = .deny :=
  merged_decision e as (fun d => d = .proceed ∨ d = .deny) (.inl rfl)
    fun a n ha => (normalize_decision e a n ha).2 h

theorem normalize_fields (e : Event) (a : Answer) (n : Normal) (h : normalize e a = some n) :
    (e ≠ .pre → n.input = none) ∧ (e ≠ .post → n.output = none) ∧
      (e = .stop → n.context = none) ∧ n.context ≠ some 0 := by
  unfold normalize at h
  split at h
  · cases h
  · split at h
    · cases h; simp [topOf]
    · split at h
      · cases h
      · cases h
        refine ⟨?_, ?_, ?_, ?_⟩
        · intro he; cases e <;> simp_all [rewrites]
        · intro he; cases e <;> simp_all [replaces]
        · intro he; simp [he, informs]
        · dsimp only
          split
          · intro hc
            have := (Option.filter_eq_some_iff.mp hc).2
            simp at this
          · simp

/-- Each event drops the fields it does not accept. -/
theorem fields_follow_event (e : Event) (as : List Answer) :
    (e ≠ .pre → (merge e as).input = none) ∧ (e ≠ .post → (merge e as).output = none) ∧
      (e = .stop → (merge e as).contexts = []) := by
  refine ⟨?_, ?_, ?_⟩
  · intro he
    simp only [merge, fold]
    split
    · rfl
    · refine List.findSome?_eq_none_iff.mpr fun n hn => ?_
      obtain ⟨a, _, ha⟩ := List.mem_filterMap.mp hn
      exact (normalize_fields e a n ha).1 he
  · intro he
    refine List.findSome?_eq_none_iff.mpr fun n hn => ?_
    obtain ⟨a, _, ha⟩ := List.mem_filterMap.mp hn
    exact (normalize_fields e a n ha).2.1 he
  · intro he
    refine List.filterMap_eq_nil_iff.mpr fun n hn => ?_
    obtain ⟨a, _, ha⟩ := List.mem_filterMap.mp hn
    exact (normalize_fields e a n ha).2.2.1 he

/-- The model reads no empty context. -/
theorem no_empty_context (e : Event) (as : List Answer) : 0 ∉ (merge e as).contexts := by
  intro h
  obtain ⟨n, hn, hc⟩ := List.mem_filterMap.mp h
  obtain ⟨a, _, ha⟩ := List.mem_filterMap.mp hn
  exact (normalize_fields e a n ha).2.2.2 hc

/-! ## The differential test -/

/-- An answer is eleven fields, as `tests/labs/hooks_model_lab.zig` writes them. -/
def parseAnswer (token : String) : Option Answer := do
  let f := token.splitOn ","
  let text (i : Nat) : Option Nat := (f[i]?).bind String.toNat?
  let top ← match f[1]? with
    | some "absent" => some Top.absent
    | some "block" => some .block
    | some "approve" => some .approve
    | some "other" => some .other
    | _ => none
  let named ← match f[4]? with
    | some "absent" => some Named.absent
    | some "same" => some .same
    | some "other" => some .other
    | _ => none
  let permission ← match f[5]? with
    | some "absent" => some Permission.absent
    | some "allow" => some .allow
    | some "ask" => some .ask
    | some "deny" => some .deny
    | some "other" => some .other
    | _ => none
  let specific : Specific :=
    { named, permission, why := text 6, input := text 7, object := f[8]? == some "1",
      output := text 9, context := text 10 }
  return { ok := f[0]? == some "1", top, reason := text 2,
           specific := if f[3]? == some "1" then some specific else none }

def parseEvent : String → Option Event
  | "session_start" => some .session
  | "user_prompt_submit" => some .prompt
  | "pre_tool_use" => some .pre
  | "post_tool_use" => some .post
  | "stop" => some .stop
  | _ => none

def render (o : Outcome) : String :=
  let decision := (reprStr o.decision).splitOn "." |>.getLast!
  let field : Option Nat → String := fun x => (x.map toString).getD "-"
  let contexts := String.intercalate "," (o.contexts.map toString)
  s!"{decision} {o.reason} {field o.input} {field o.output} [{contexts}]"

def answer (line : String) : String :=
  let tokens := (line.splitOn " ").filter (· ≠ "")
  match (tokens[0]?).bind parseEvent, (tokens.drop 1).mapM parseAnswer with
  | some e, some answers => render (merge e answers)
  | _, _ => "bad case"

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Hooks.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
