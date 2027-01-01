/-
One process's side of an inbox, for every limit, every number of messages and every length of a
run. `Inbox.tla` model-checks the laws with at most four processes that have one request each.

`step` is `step` of `bindings/zig/core/inbox.zig`, rule for rule, and `tests/labs/inbox_model_lab.zig`
compares the two. `no_overlap` proves the arithmetic of the lease (`Lease timing` in the chapter),
which no other check reaches. `Inbox_log.lean` proves what the rows of the log guarantee.
-/

inductive Role where
  | idle | waiting | owning | done
  deriving DecidableEq, Repr

inductive Mine where
  | queued | claimed
  deriving DecidableEq

structure State where
  role : Role := .idle
  limit : Nat := 64
  active : Nat := 0
  served : Bool := false
  lost : Bool := false
  deriving DecidableEq

inductive Event where
  | lease (acquired : Bool) (mine : Mine)
  | held (unclaimed : Nat)
  | poll (answered : Bool)
  | stranded
  | listed (seqs : List Nat)
  | handle (own known : Bool)
  | answered
  | quiet (unclaimed : Nat)
  | stopped

inductive Plan where
  | none | own | withdraw | lost | enqueue | inbox_full | try_lease | again | done
  | claim (seq : Nat)
  | admit | existing | release | stop
  deriving DecidableEq

def oldest (first : Nat) (rest : List Nat) : Nat := rest.foldl min first

def step (s : State) : Event → State × Plan
  | .lease acquired mine =>
    match s.role with
    | .idle =>
      if acquired then ({ role := .owning, limit := s.limit }, .own) else (s, .none)
    | .waiting =>
      if !acquired then (s, .none)
      else if mine = .claimed then ({ role := .owning, limit := s.limit, lost := true }, .lost)
      else ({ role := .owning, limit := s.limit }, .withdraw)
    | _ => (s, .none)
  | .held unclaimed =>
    if s.role ≠ .idle then (s, .none)
    else if s.limit ≤ unclaimed then ({ s with role := .done }, .inbox_full)
    else ({ s with role := .waiting }, .enqueue)
  | .poll answered =>
    if s.role ≠ .waiting then (s, .none)
    else if answered then ({ s with role := .done }, .done)
    else (s, .try_lease)
  | .stranded => if s.role ≠ .waiting then (s, .none) else ({ s with role := .idle }, .again)
  | .listed seqs =>
    match seqs with
    | [] => (s, .none)
    | first :: rest =>
      if s.role ≠ .owning then (s, .none)
      else ({ s with active := s.active + 1 }, .claim (oldest first rest))
  | .handle own known =>
    if s.role ≠ .owning then (s, .none)
    else if own then
      if s.served && !s.lost then (s, .none)
      else ({ s with served := true, lost := false }, if known then .existing else .admit)
    else if s.active = 0 then (s, .none)
    else (s, if known then .existing else .admit)
  | .answered =>
    if s.role ≠ .owning ∨ s.active = 0 then (s, .none)
    else ({ s with active := s.active - 1 }, .none)
  | .quiet unclaimed =>
    if s.role ≠ .owning then (s, .none)
    else if !s.served || s.lost || s.active ≠ 0 || unclaimed ≠ 0 then (s, .none)
    else ({ s with role := .done }, .release)
  | .stopped =>
    if s.role ≠ .owning then (s, .none) else ({ s with role := .done }, .stop)

/-- The states and plans of a run, one pair for each event. -/
def run (s : State) : List Event → State
  | [] => s
  | e :: es => run (step s e).1 es

/-! ## The laws of one step -/

/-- X1: only a process that owns the session claims, admits, answers or releases. -/
theorem acts_as_owner (s : State) (e : Event)
    (h : (∃ n, (step s e).2 = .claim n) ∨ (step s e).2 = .admit ∨ (step s e).2 = .existing ∨
      (step s e).2 = .release ∨ (step s e).2 = .stop) : s.role = .owning := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all

/-- X1: a process becomes the owner only with the lease. -/
theorem owns_with_lease (s : State) (e : Event) (h : s.role ≠ .owning)
    (now : (step s e).1.role = .owning) : ∃ mine, e = .lease true mine := by
  cases e <;> simp only [step] at now <;> (repeat' split at now) <;> simp_all

/-- X2: a sender takes its message back only while no owner claimed it. -/
theorem withdraws_unclaimed (s : State) (e : Event) (h : (step s e).2 = .withdraw) :
    s.role = .waiting ∧ e = .lease true .queued := by
  cases e with
  | lease acquired mine =>
    cases mine <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all
  | _ => simp only [step] at h <;> (repeat' split at h) <;> simp_all

theorem oldest_least (rest : List Nat) (first : Nat) :
    (oldest first rest = first ∨ oldest first rest ∈ rest) ∧ oldest first rest ≤ first ∧
      ∀ t ∈ rest, oldest first rest ≤ t := by
  induction rest generalizing first with
  | nil => simp [oldest]
  | cons x xs ih =>
    obtain ⟨one, two, three⟩ := ih (min first x)
    simp only [oldest, List.foldl_cons] at *
    refine ⟨?_, by omega, ?_⟩
    · rcases one with h | h
      · rcases Nat.le_total first x with le | le
        · left; omega
        · right; simp; left; omega
      · right; simp [h]
    · intro t m
      rcases List.mem_cons.mp m with rfl | m
      · omega
      · exact three t m

/-- X3: the owner claims a message of its list, and none in the list is older. -/
theorem claims_oldest (s : State) (seqs : List Nat) (n : Nat)
    (h : (step s (.listed seqs)).2 = .claim n) : n ∈ seqs ∧ ∀ t ∈ seqs, n ≤ t := by
  cases seqs with
  | nil => simp [step] at h
  | cons first rest =>
    simp only [step] at h
    split at h
    · simp at h
    · simp only [Plan.claim.injEq] at h
      subst h
      obtain ⟨one, two, three⟩ := oldest_least rest first
      constructor
      · rcases one with e | e <;> simp [e]
      · intro t m
        rcases List.mem_cons.mp m with rfl | m
        · exact two
        · exact three t m

/-- X4: a release leaves no claim, no message and no request of the owner's own behind. -/
theorem releases_quiet (s : State) (e : Event) (h : (step s e).2 = .release) :
    s.active = 0 ∧ s.served = true ∧ s.lost = false ∧ e = .quiet 0 := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all

/-- X5: a waiting sender without an answer tries the lease, and with the lease it always ends its
own message: withdrawn when no owner claimed it, else lost. -/
theorem sender_moves (s : State) (h : s.role = .waiting) (mine : Mine) :
    (step s (.poll false)).2 = .try_lease ∧
      (step s (.lease true mine)).2 = (if mine = .claimed then .lost else .withdraw) := by
  cases mine <;> simp [step, h]

/-- X5: a sender whose claimer stopped under another owner starts again, and the inbox takes its
message or refuses it. It waits for no lease. -/
theorem stranded_sends_again (s : State) (h : s.role = .waiting) (unclaimed : Nat) :
    (step s .stranded).2 = .again ∧
      (step (step s .stranded).1 (.held unclaimed)).2 =
        (if s.limit ≤ unclaimed then .inbox_full else .enqueue) := by
  by_cases full : s.limit ≤ unclaimed <;> simp [step, h, full]

/-- X6: a request that the journal holds is never admitted again. -/
theorem known_never_admitted (s : State) (own : Bool) :
    (step s (.handle own true)).2 ≠ .admit := by
  simp only [step]
  (repeat' split) <;> simp_all

/-- X7: a message joins the inbox only below the limit. -/
theorem enqueues_below_limit (s : State) (e : Event) (h : (step s e).2 = .enqueue) :
    ∃ n, e = .held n ∧ n < s.limit := by
  cases e <;> simp only [step] at h <;> (repeat' split at h) <;> simp_all

/-! ## The laws of a run -/

/-- A process that ended stays ended and plans nothing, so it answers or releases once. -/
theorem done_is_quiet (s : State) (e : Event) (h : s.role = .done) : step s e = (s, .none) := by
  cases e <;> simp only [step, h] <;> (repeat' split) <;> simp_all

theorem done_stays (es : List Event) (s : State) (h : s.role = .done) : run s es = s := by
  induction es with
  | nil => rfl
  | cons e es ih => simp [run, done_is_quiet s e h, ih]

/-- Only an owner has claims. -/
def Valid (s : State) : Prop := s.role = .idle ∨ s.role = .waiting → s.active = 0 ∧ s.lost = false

theorem valid_step (s : State) (e : Event) (h : Valid s) : Valid (step s e).1 := by
  unfold Valid at *
  cases e <;> simp only [step] <;> (repeat' split) <;> simp_all

def claims (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (match (step s e).2 with | .claim _ => 1 | _ => 0) + claims (step s e).1 es

/-- The answers that `es` reports for a claim that is open. -/
def answers (s : State) : List Event → Nat
  | [] => 0
  | e :: es =>
    (match e with
      | .answered => if s.role = .owning ∧ s.active ≠ 0 then 1 else 0
      | _ => 0) + answers (step s e).1 es

theorem balance_step (s : State) (e : Event) (h : Valid s) :
    s.active + (match (step s e).2 with | .claim _ => 1 | _ => 0) =
      (match e with
        | .answered => if s.role = .owning ∧ s.active ≠ 0 then 1 else 0
        | _ => 0) + (step s e).1.active := by
  unfold Valid at h
  cases e <;> simp only [step] <;> (repeat' split) <;> simp_all <;> omega

/-- For every run: each claim is answered or still open. -/
theorem claims_balance (es : List Event) (s : State) (h : Valid s) :
    s.active + claims s es = answers s es + (run s es).active := by
  induction es generalizing s with
  | nil => simp [claims, answers, run]
  | cons e es ih =>
    have one := balance_step s e h
    have rest := ih (step s e).1 (valid_step s e h)
    simp only [claims, answers, run]
    omega

/-- X4 for every run from the start: at a release, the owner answered as many messages as it
claimed. -/
theorem release_answers_all (es : List Event) (limit : Nat) (e : Event)
    (h : (step (run { limit } es) e).2 = .release) :
    claims { limit } es = answers { limit } es := by
  have quiet := (releases_quiet _ e h).1
  have sum := claims_balance es { limit } (by simp [Valid])
  simp only [quiet] at sum
  omega

/-! ## Lease timing

Times are true times in ms, and `ahead` is how far a process's wall clock runs ahead of them. The
owner renews at `t₀` with a term of `T`. -/

/-- The deadline that the owner writes, on its own wall clock. -/
def deadline (t₀ ahead T : Int) : Int := t₀ + ahead + T

/-- X1 between owners that both act: while the clocks differ by `s` and work outlives its check by
at most `g`, `s + g ≤ ⌊T/4⌋` suffices. The owner checks its age at `t`, before `T - ⌊T/4⌋`, and
its work ends at `done`. A challenger that reads the lease as free at `now` finds that work ended.
`src/inbox/log.blood` reads a lease as free when `until <= now`. -/
theorem no_overlap (T t₀ owner challenger g t done now : Int)
    (margin : challenger - owner + g ≤ T / 4)
    (checked : t - t₀ < T - T / 4) (ends : done ≤ t + g)
    (free : deadline t₀ owner T ≤ now + challenger) : done < now := by
  unfold deadline at free
  omega

/-- The bound is exact: one ms past it, an overlap exists. -/
theorem margin_is_tight (T : Int) (h : 4 ≤ T) (owner challenger g : Int)
    (past : challenger - owner + g = T / 4 + 1) :
    ∃ t₀ t done now : Int, t₀ ≤ t ∧ t - t₀ < T - T / 4 ∧ done ≤ t + g ∧
      deadline t₀ owner T ≤ now + challenger ∧ now ≤ done := by
  refine ⟨0, T - T / 4 - 1, T - T / 4 - 1 + g, T + owner - challenger, ?_, ?_, ?_, ?_, ?_⟩ <;>
    (try simp only [deadline]) <;> omega

/-- A later renewal, `gain` ms of true time further from the wall clock that the owner read once.
Each renewal starts the age again, so only the drift between the two clocks joins the skew. -/
theorem no_overlap_after_drift (T renewed owner challenger g gain t done now : Int)
    (margin : challenger - owner - gain + g ≤ T / 4)
    (checked : t - renewed < T - T / 4) (ends : done ≤ t + g)
    (free : deadline renewed (owner + gain) T ≤ now + challenger) : done < now :=
  no_overlap T renewed (owner + gain) challenger g t done now (by omega) checked ends free

/-! ## The executable model

`lean --run Inbox.lean CASES` reads one case per line: the limit, then the events. It prints the
plan and the state after each event. -/

def parseNats (t : String) : Option (List Nat) :=
  if t = "" then some [] else (t.splitOn ",").mapM String.toNat?

def parseEvent (t : String) : Option Event :=
  match t.splitOn ":" with
  | ["lease", "0", "q"] => some (.lease false .queued)
  | ["lease", "0", "c"] => some (.lease false .claimed)
  | ["lease", "1", "q"] => some (.lease true .queued)
  | ["lease", "1", "c"] => some (.lease true .claimed)
  | ["held", n] => n.toNat?.map .held
  | ["poll", b] => some (.poll (b = "1"))
  | ["listed", seqs] => (parseNats seqs).map .listed
  | ["handle", own, known] => some (.handle (own = "1") (known = "1"))
  | ["answered"] => some .answered
  | ["quiet", n] => n.toNat?.map .quiet
  | ["stopped"] => some .stopped
  | ["stranded"] => some .stranded
  | _ => none

def bit (b : Bool) : String := if b then "1" else "0"

def Role.name : Role → String
  | .idle => "idle" | .waiting => "waiting" | .owning => "owning" | .done => "done"

def Plan.name : Plan → String
  | .none => "none" | .own => "own" | .withdraw => "withdraw" | .lost => "lost"
  | .enqueue => "enqueue" | .inbox_full => "inbox_full" | .try_lease => "try_lease"
  | .again => "again" | .done => "done" | .claim n => s!"claim{n}" | .admit => "admit" | .existing => "existing"
  | .release => "release" | .stop => "stop"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some limit := (tokens[0]?).bind String.toNat? | return "bad limit"
  let mut s : State := { limit }
  let mut out := ""
  for t in tokens.drop 1 do
    let some e := parseEvent t | return s!"bad event {t}"
    let (next, plan) := step s e
    s := next
    out := out ++ s!"{plan.name},{s.role.name},{s.active},{bit s.served}{bit s.lost} "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Inbox.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
