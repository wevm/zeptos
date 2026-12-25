/-
Context compaction, for histories, settings and runs of any length. `Compaction.tla` model-checks
the laws for at most seven messages of one token each. This file proves them for all, in core Lean
with no library.

`step` is `step` of `src/core/compaction.zig`, rule for rule, in `Nat`, and `Option.none` stands
where the Zig code asserts what its caller owes. `World` adds the history that the engine keeps
beside the core and changes as the plans say. `scan` reads a history as a provider does and refuses
a result without its call, or a call without its results. `Good` holds in every reachable world, and
each law follows from it. `tests/labs/compaction_model_lab.zig` compares `step`, `threshold` and
`pack` here with the Zig code.
-/

inductive Phase where
  | idle | tools | call | compacting
  deriving DecidableEq, Repr

inductive Asking where
  | provider | «local»
  deriving DecidableEq, Repr

inductive Mode where
  | auto | recovery | manual | switch_model
  deriving DecidableEq, Repr

/-- The step that a resumed turn's log holds at a boundary. -/
inductive Logged where
  | none | call | compact
  deriving DecidableEq

structure Summary where
  tokens : Nat
  summary : Nat
  replaced : Nat
  held : Nat
  deriving DecidableEq

inductive Event where
  | prompt (tokens : Nat)
  | reply (calls tokens : Nat) (message : Bool)
  | result (tokens : Nat)
  | appended (messages tokens : Nat)
  | boundary (steers tokens : Nat) (logged : Logged)
  | overflow
  | summarized (summary : Summary)
  | failed | cancelled | compact | ended | stored
  | switched (foreign : Bool)
  /-- The engine writes the threshold and whether the provider compacts, which no step changes. -/
  | settings (threshold : Option Nat) (provider : Bool)
  deriving DecidableEq

inductive Plan where
  | none
  | call (steers : Nat)
  | compact (cut : Nat) (mode : Mode) (asking : Asking) (steers : Nat)
  | «local»
  | commit (cut steers : Nat) (block : Bool)
  | discard (steers : Nat)
  | fail | busy
  deriving DecidableEq

structure State where
  threshold : Option Nat := .none
  provider : Bool := false
  phase : Phase := .idle
  mode : Mode := .auto
  asking : Asking := .local
  summary : Bool := false
  fresh : Bool := false
  recovered : Bool := false
  foreign : Bool := false
  opened : Nat := 0
  held : Nat := 0
  rapid : Nat := 0
  rounds : Nat := 3
  len : Nat := 0
  anchor : Nat := 0
  cut : Nat := 0
  made : Nat := 0
  stored : Nat := 0
  estimate : Nat := 0
  deriving DecidableEq

/-- The largest `u64`, where the Zig code's `+|` stops. -/
def sat (n : Nat) : Nat := min n (2 ^ 64 - 1)

/-! ## The core -/

/-- The harness whose rule sets the threshold. -/
inductive Rule where
  | claude | codex | generic

def threshold (window : Nat) (limit : Option Nat) (rule : Rule) : Nat :=
  match rule, limit with
  | .codex, _ => min (limit.getD window) (window / 10 * 9 + window % 10 * 9 / 10)
  | _, some l => min l window
  | .generic, .none => window / 100 * 80 + window % 100 * 80 / 100
  | .claude, .none =>
    if window ≤ 33000 then window / 100 * 95 + window % 100 * 95 / 100 else window - 33000

/-- The messages at history's head that no compaction summarizes again: a readable summary. -/
def floor (s : State) : Nat := if s.summary && !s.foreign then 1 else 0

def allowed (s : State) : Bool := !s.fresh && !(decide (2 ≤ s.rapid) && decide (s.rounds < 3))

def due (s : State) (tokens : Nat) : Bool :=
  match s.threshold with
  | some t => decide (t ≤ sat (s.estimate + tokens))
  | .none => false

def start (s : State) (mode : Mode) (cut steers : Nat) : State × Plan :=
  let asking := if s.provider && mode != .recovery then .provider else .local
  ({ s with phase := .compacting, mode, cut, held := steers, asking, made := s.made + 1 },
    .compact cut mode asking steers)

def call (s : State) (steers tokens : Nat) : State × Plan :=
  ({ s with
      len := s.len + steers
      estimate := sat (s.estimate + tokens)
      made := s.made + steers
      phase := .call },
    .call steers)

def abandon (s : State) : State × Plan :=
  ({ s with phase := .idle, held := 0, made := s.made + 1 }, .fail)

def boundary (s : State) (steers tokens : Nat) (logged : Logged) : Option (State × Plan) :=
  if s.phase ≠ .tools ∨ s.opened ≠ 0 then some (s, .none)
  else match logged with
  | .call => some (call s steers tokens)
  | .compact =>
    if floor s < s.anchor then
      some (start s (if s.foreign then .switch_model else .auto) s.anchor steers)
    else .none
  | .none =>
    if s.foreign then some (start s .switch_model s.anchor steers)
    else if due s tokens && allowed s && decide (floor s < s.anchor) then
      some (start s .auto s.anchor steers)
    else some (call s steers tokens)

def shrinks (s : State) (z : Summary) : Bool :=
  s.asking == .provider || s.mode == .switch_model || decide (z.summary < z.replaced)

def nextRapid (s : State) : Nat :=
  match s.mode with
  | .auto => if s.rounds < 3 then min (s.rapid + 1) 2 else 1
  | .recovery => 1
  | .manual | .switch_model => 0

def commit (s : State) (z : Summary) : State × Plan :=
  ({ s with
      len := 1 + (s.len - s.cut) + s.held
      anchor := 1
      summary := true
      estimate := z.tokens
      held := 0
      foreign := false
      fresh := true
      rapid := nextRapid s
      rounds := 0
      phase := if s.mode = .manual then .idle else .tools
      made := s.made + 1 },
    .commit s.cut s.held (s.asking == .provider))

def forgo (s : State) (z : Summary) : State × Plan :=
  ({ s with
      len := s.len + s.held
      estimate := sat (s.estimate + z.held)
      made := s.made + 1
      held := 0
      fresh := true
      phase := .tools },
    .discard s.held)

def step (s : State) (e : Event) : Option (State × Plan) :=
  match e with
  | .prompt tokens =>
    if s.phase = .idle then
      some ({ s with
        len := s.len + 1
        anchor := s.len
        estimate := sat (s.estimate + tokens)
        opened := 0
        recovered := false
        phase := .tools
        made := s.made + 1 }, .none)
    else .none
  | .reply calls tokens message =>
    if s.phase = .call ∧ s.stored = s.made ∧ (message = false → calls = 0) then
      some ({ s with
        anchor := s.len
        len := s.len + message.toNat
        opened := calls
        estimate := tokens
        fresh := false
        rounds := min (s.rounds + 1) 3
        phase := .tools
        made := s.made + 1 }, .none)
    else .none
  | .result tokens =>
    if s.phase = .tools ∧ 0 < s.opened then
      some ({ s with
        opened := s.opened - 1
        len := if s.opened = 1 then s.len + 1 else s.len
        estimate := sat (s.estimate + tokens)
        made := s.made + 1 }, .none)
    else .none
  | .appended messages tokens =>
    if s.phase = .tools ∧ s.opened = 0 then
      some ({ s with len := s.len + messages, estimate := sat (s.estimate + tokens) }, .none)
    else .none
  | .boundary steers tokens logged => boundary s steers tokens logged
  | .overflow =>
    if s.phase = .call then
      if s.recovered ∨ s.anchor ≤ floor s then some (abandon s)
      else some (start { s with recovered := true } .recovery s.anchor 0)
    else .none
  | .summarized z =>
    if s.phase ≠ .compacting ∨ s.stored < s.made then some (s, .none)
    else if shrinks s z then some (commit s z)
    else if s.mode = .auto then some (forgo s z)
    else some (abandon s)
  | .failed =>
    if s.phase ≠ .compacting then some (s, .none)
    else if s.asking = .provider then some ({ s with asking := .local }, .local)
    else some (abandon s)
  | .cancelled => if s.phase ≠ .compacting then some (s, .none) else some (abandon s)
  | .compact =>
    if s.phase ≠ .idle then some (s, .busy)
    else if s.len ≤ floor s then some (s, .none)
    else some (start s .manual s.len 0)
  | .ended =>
    if s.phase = .tools ∨ s.phase = .call then
      some ({ s with phase := .idle, opened := 0, made := s.made + 1 }, .none)
    else .none
  | .stored => if s.stored < s.made then some ({ s with stored := s.stored + 1 }, .none) else .none
  | .switched foreign =>
    if s.phase = .idle ∧ (foreign = true → s.summary = true) then
      some ({ s with foreign }, .none)
    else .none
  | .settings threshold provider => some ({ s with threshold, provider }, .none)

/-! ## The history beside the core -/

/-- A segment of history. A reply and its results carry the number of calls. -/
inductive Msg where
  | prompt | reply (calls : Nat) | results (calls : Nat) | steer | notice | summary
  deriving DecidableEq

/-- Reads a history with `owed` calls unanswered before it, as a provider does: results come right
after their reply and answer every call. Returns the calls still unanswered at its end. -/
def scan : Nat → List Msg → Option Nat
  | owed, [] => some owed
  | 0, .reply calls :: rest => scan calls rest
  | 0, .results _ :: _ => .none
  | 0, _ :: rest => scan 0 rest
  | owed + 1, .results calls :: rest => if calls = owed + 1 then scan 0 rest else .none
  | _ + 1, _ :: _ => .none

/-- History after a commit, before the steers join it. -/
def pack (α : Type) (history : List α) (cut : Nat) (summary : α) : List α :=
  summary :: history.drop cut

structure World where
  core : State := {}
  history : List Msg := []
  /-- The calls of the last reply. -/
  batch : Nat := 0

/-- What the engine does with history for an event and its plan. -/
def carry (w : World) (e : Event) (p : Plan) : List Msg :=
  match e, p with
  | .prompt _, _ => w.history ++ [.prompt]
  | .reply calls _ message, _ => if message then w.history ++ [.reply calls] else w.history
  | .result _, _ => if w.core.opened = 1 then w.history ++ [.results w.batch] else w.history
  | .appended messages _, _ => w.history ++ List.replicate messages .notice
  | _, .call steers => w.history ++ List.replicate steers .steer
  | _, .commit cut steers _ => pack Msg w.history cut .summary ++ List.replicate steers .steer
  | _, .discard steers => w.history ++ List.replicate steers .steer
  | _, _ => w.history

/-- What the engine owes the core besides its assertions. It answers every open call before it ends
a turn. A log whose model could not read the block at history's head holds a summary call. -/
def owes (s : State) : Event → Bool
  | .ended => s.opened == 0
  | .boundary _ _ .call => !s.foreign
  | _ => true

def World.step (w : World) (e : Event) : Option World :=
  if !owes w.core e then .none
  else match _root_.step w.core e with
  | .none => .none
  | some (core, plan) => some {
      core
      history := carry w e plan
      batch := match e with
        | .reply calls _ _ => calls
        | _ => w.batch }

def World.run (w : World) : List Event → Option World
  | [] => some w
  | e :: es => (w.step e).bind (·.run es)

/-! ## Scanning -/

theorem scan_append (a b : List Msg) (owed : Nat) :
    scan owed (a ++ b) = (scan owed a).bind (scan · b) := by
  induction a generalizing owed with
  | nil => simp [scan]
  | cons m a ih =>
    cases owed <;> cases m <;> simp [scan, ih]
    split <;> simp

theorem scan_steers (n : Nat) : scan 0 (List.replicate n .steer) = some 0 := by
  induction n <;> simp_all [scan, List.replicate_succ]

theorem scan_notices (n : Nat) : scan 0 (List.replicate n .notice) = some 0 := by
  induction n <;> simp_all [scan, List.replicate_succ]

/-- Two complete parts make a complete history, and a complete first part leaves the second. -/
theorem scan_drop (h : List Msg) (cut : Nat) (before : scan 0 (h.take cut) = some 0) :
    scan 0 (h.drop cut) = scan 0 h := by
  conv => rhs; rw [← List.take_append_drop cut h, scan_append, before]
  rfl

/-! ## The invariant -/

structure Good (w : World) : Prop where
  len : w.core.len = w.history.length
  anchor : w.core.anchor ≤ w.core.len
  stored : w.core.stored ≤ w.core.made
  /-- The messages before the round end with every call answered. -/
  before : scan 0 (w.history.take w.core.anchor) = some 0
  /-- History is complete, or its last reply waits for its results. -/
  paired : scan 0 w.history = some (if w.core.opened = 0 then 0 else w.batch)
  opened : w.core.opened ≠ 0 → w.core.phase = .tools ∧ w.core.opened ≤ w.batch
  held : w.core.phase ≠ .compacting → w.core.held = 0
  cut : w.core.phase = .compacting →
    w.core.cut = (if w.core.mode = .manual then w.core.len else w.core.anchor) ∧
      floor w.core < w.core.cut
  auto : w.core.phase = .compacting → w.core.mode = .auto ∨ w.core.mode = .recovery →
    w.core.foreign = false
  recovery : w.core.phase = .compacting → w.core.mode = .recovery → w.core.asking = .local
  foreign : w.core.foreign = true → w.core.summary = true ∧ w.core.phase ≠ .call
  /-- A summary leads history or is nowhere in it. -/
  head : w.core.summary = decide (w.history.head? = some .summary)
  tail : .summary ∉ w.history.tail
  /-- A round starts after the summary. -/
  after : w.core.summary = true → 1 ≤ w.core.anchor

theorem good_init : Good {} := by
  constructor <;> simp [scan]

/-- A restart rebuilds any complete history, with a summary at most at its head. -/
theorem good_restored (h : List Msg) (complete : scan 0 h = some 0) (tail : .summary ∉ h.tail)
    (estimate : Nat) :
    Good {
      core := {
        len := h.length, anchor := h.length, estimate
        summary := decide (h.head? = some .summary) }
      history := h } := by
  constructor <;> simp_all
  cases h <;> simp

theorem head_append (h : List Msg) (m : List Msg) (none : .summary ∉ m) :
    ((h ++ m).head? = some .summary ↔ h.head? = some .summary) := by
  cases h with
  | cons => simp
  | nil =>
    cases m with
    | nil => simp
    | cons x m => simp at none ⊢; exact fun e => none.1 e.symm

theorem tail_append (h : List Msg) (m : List Msg) (none : .summary ∉ m)
    (tail : .summary ∉ h.tail) : .summary ∉ (h ++ m).tail := by
  cases h with
  | cons => simp_all
  | nil => simp; exact fun e => none (List.mem_of_mem_tail e)

theorem steer_free (n : Nat) : Msg.summary ∉ List.replicate n Msg.steer := by simp
theorem notice_free (n : Nat) : Msg.summary ∉ List.replicate n Msg.notice := by simp

/-- Messages that join the end of a complete history keep it `Good`. The core moves from `w.core`
to `next`, which counts them. -/
theorem good_grow (w : World) (h : Good w) (next : State) (m : List Msg) (batch : Nat)
    (complete : w.core.opened = 0) (whole : scan 0 m = some 0) (free : .summary ∉ m)
    (len : next.len = w.core.len + m.length)
    (anchor : next.anchor = w.core.anchor ∨ next.anchor = w.core.len)
    (opened : next.opened = 0) (stored : next.stored ≤ next.made)
    (phase : next.phase ≠ .compacting) (held : next.held = 0)
    (foreign : next.foreign = true → w.core.foreign = true ∧ next.phase ≠ .call)
    (summary : next.summary = w.core.summary) :
    Good { core := next, history := w.history ++ m, batch } := by
  obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
  simp only [complete, ite_true] at g5
  constructor <;> simp only [phase, opened, held, List.length_append] <;> try (simp; done)
  · omega
  · omega
  · exact stored
  · rcases anchor with a | a
    · rw [a, List.take_append_of_le_length (by omega)]; exact g4
    · rw [a, List.take_append_of_le_length (by omega), List.take_of_length_le (by omega)]
      exact g5
  · rw [scan_append, g5]; exact whole
  · intro f
    obtain ⟨a, b⟩ := foreign f
    exact ⟨by rw [summary]; exact (g11 a).1, b⟩
  · rw [summary, g12]
    exact decide_eq_decide.2 (head_append _ _ free).symm
  · exact tail_append _ _ free g13
  · intro f
    have := g14 (summary ▸ f)
    omega

/-- A compaction starts where every call has its results, and leaves history alone (C1, C4). -/
theorem good_start (w : World) (h : Good w) (mode : Mode) (steers : Nat) (batch : Nat)
    (complete : w.core.opened = 0)
    (more : floor w.core < if mode = .manual then w.core.len else w.core.anchor)
    (mine : mode = .auto ∨ mode = .recovery → w.core.foreign = false) :
    Good {
      core := (start w.core mode (if mode = .manual then w.core.len else w.core.anchor) steers).1
      history := w.history, batch } := by
  obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
  constructor <;> simp_all [start, floor]
  omega

/-- A turn or a compaction that fails leaves history as it was (C4). -/
theorem good_abandon (w : World) (h : Good w) (complete : w.core.opened = 0) (batch : Nat)
    (recovered : Bool) :
    Good { core := (abandon { w.core with recovered }).1, history := w.history, batch } := by
  obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
  constructor <;> simp_all [abandon]
  omega

theorem complete_unless_tools (w : World) (h : Good w) (p : w.core.phase ≠ .tools) :
    w.core.opened = 0 :=
  Decidable.byContradiction fun q => p (h.opened q).1

/-- The commit replaces the messages before the cut with one summary (C2, C3, C11). -/
theorem good_commit (w : World) (h : Good w) (p : w.core.phase = .compacting) (z : Summary)
    (batch : Nat) :
    Good {
      core := (commit w.core z).1
      history := pack Msg w.history w.core.cut .summary ++ List.replicate w.core.held .steer
      batch } := by
  have complete := complete_unless_tools w h (by simp [p])
  have cut := (h.cut p).1
  have short : w.core.cut ≤ w.history.length := by
    have := h.anchor; have := h.len; split at cut <;> omega
  have kept : scan 0 (w.history.drop w.core.cut) = some 0 := by
    have paired := h.paired
    simp only [complete, ite_true] at paired
    rw [scan_drop _ _ ?_, paired]
    rw [cut]
    split
    · rw [h.len, List.take_length]; exact paired
    · exact h.before
  have phase : (if w.core.mode = .manual then Phase.idle else .tools) ≠ .compacting := by
    split <;> simp
  constructor <;> simp only [commit, pack]
  · simp [h.len]; omega
  · omega
  · have := h.stored; omega
  · simp [scan]
  · simp [complete, scan, scan_append, kept, scan_steers]
  · simp [complete]
  · simp
  · simp [phase]
  · simp [phase]
  · simp [phase]
  · simp
  · simp
  · simp only [List.cons_append, List.tail_cons, List.mem_append, not_or]
    refine ⟨fun m => ?_, steer_free _⟩
    have pos : 0 < w.core.cut := Nat.lt_of_le_of_lt (Nat.zero_le _) (h.cut p).2
    apply h.tail
    obtain ⟨n, hn⟩ : ∃ n, w.core.cut = n + 1 := ⟨w.core.cut - 1, by omega⟩
    rw [hn, Nat.add_comm, ← List.drop_drop, List.drop_one] at m
    exact List.mem_of_mem_drop m
  · simp

theorem good_boundary (w : World) (h : Good w) (steers tokens : Nat) (logged : Logged)
    (owed : owes w.core (.boundary steers tokens logged) = true) (next : State) (plan : Plan)
    (is : boundary w.core steers tokens logged = some (next, plan)) :
    Good {
      core := next
      history := carry w (.boundary steers tokens logged) plan
      batch := w.batch } := by
  unfold boundary at is
  split at is
  · cases is; exact h
  next at_ =>
  obtain ⟨p, complete⟩ : w.core.phase = .tools ∧ w.core.opened = 0 := by
    simp only [not_or, Decidable.not_not] at at_; exact at_
  have go (foreign : w.core.foreign = false) :
      Good {
        core := (call w.core steers tokens).1
        history := w.history ++ List.replicate steers .steer
        batch := w.batch } := by
    apply good_grow w h _ _ _ complete (scan_steers _) (steer_free _) <;> simp [call, complete]
    · have := h.stored; omega
    · exact h.held (by simp [p])
    · simp [foreign]
  have summarize (mode : Mode) (keeps : mode ≠ .manual) (more : floor w.core < w.core.anchor)
      (mine : mode = .auto ∨ mode = .recovery → w.core.foreign = false) :
      Good {
        core := (start w.core mode w.core.anchor steers).1
        history := w.history
        batch := w.batch } := by
    have := good_start w h mode steers w.batch complete (by simpa [keeps] using more) mine
    simpa only [keeps, ite_false] using this
  have ahead (foreign : w.core.foreign = true) : floor w.core < w.core.anchor := by
    have := h.after (h.foreign foreign).1
    simp [floor, foreign]; omega
  split at is
  · next l => cases is; exact go (by simpa [owes] using owed)
  · split at is
    · next more =>
      cases is
      split
      · next f => exact summarize _ (by simp) more (by simp)
      · next f => exact summarize _ (by simp) more (by simpa using f)
    · cases is
  · split at is
    · next f => cases is; exact summarize _ (by simp) (ahead f) (by simp)
    · next f =>
      split at is
      · next d =>
        cases is
        simp only [Bool.and_eq_true, decide_eq_true_eq] at d
        exact summarize _ (by simp) d.2 (by simpa using f)
      · cases is; exact go (by simpa using f)

theorem good_step (w next : World) (e : Event) (h : Good w) (is : w.step e = some next) :
    Good next := by
  unfold World.step at is
  split at is
  · cases is
  next owed =>
  simp only [Bool.not_eq_true', Bool.not_eq_false] at owed
  split at is
  · cases is
  next core plan stepped =>
  cases is
  have complete := complete_unless_tools w h
  have idle := h.held
  have stored := h.stored
  cases e with
  | prompt tokens =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    apply good_grow w h _ [.prompt] _ (complete (by simp [p])) rfl (by simp) <;> simp_all <;> omega
  | reply calls tokens message =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    obtain ⟨p, all, some_⟩ := p
    have none_ := complete (by simp [p])
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    simp only [none_, ite_true] at g5
    have led : w.core.summary = true → 1 ≤ w.core.len := fun f => by have := g14 f; omega
    have calm : w.core.foreign = true → w.core.summary = true ∧ Phase.tools ≠ .call :=
      fun f => ⟨(g11 f).1, by simp⟩
    cases message
    · have few := some_ rfl
      subst few
      refine ⟨g1, Nat.le_refl _, by simp only; omega, ?_, g5, by simp, fun _ => idle (by simp [p]),
        by simp, by simp, by simp, calm, g12, g13, led⟩
      simp only [carry, g1]
      rw [ite_eq_right (by simp), List.take_length]
      exact g5
    · refine ⟨by simp [carry, g1], by simp, by simp only; omega, ?_, ?_, by simp,
        fun _ => idle (by simp [p]), by simp, by simp, by simp, calm, ?_, ?_, led⟩
      · simp [carry, g1, g5]
      · simp [carry, scan_append, g5, scan]
      · rw [g12]
        exact decide_eq_decide.2 (head_append _ _ (by simp)).symm
      · exact tail_append _ _ (by simp) g13
  | result tokens =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    obtain ⟨p, some_⟩ := p
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    have few := (g6 (by omega)).2
    have calm : w.core.foreign = true → w.core.summary = true ∧ w.core.phase ≠ .call :=
      fun f => ⟨(g11 f).1, by simp [p]⟩
    have not_ : w.core.phase ≠ .compacting := by simp [p]
    rw [ite_eq_right (by omega)] at g5
    by_cases last : w.core.opened = 1
    · refine ⟨by simp [carry, last, g1], by simp [last]; omega, by simp only; omega, ?_, ?_,
        by simp [last], g7, fun c => absurd c not_, fun c => absurd c not_, g10, calm, ?_, ?_, g14⟩
      · simp only [carry, last, ite_true]
        rw [List.take_append_of_le_length (by omega)]
        exact g4
      · obtain ⟨n, hn⟩ : ∃ n, w.batch = n + 1 := ⟨w.batch - 1, by omega⟩
        simp [carry, last, scan_append, g5, hn, scan]
      · simp only [carry, last, ite_true, g12]
        exact decide_eq_decide.2 (head_append _ _ (by simp)).symm
      · simp only [carry, last, ite_true]
        exact tail_append _ _ (by simp) g13
    · refine ⟨by simp [carry, last, g1], by simp [last]; omega, by simp only; omega, ?_, ?_,
        fun _ => ⟨p, by simp only; omega⟩, g7, fun c => absurd c not_, fun c => absurd c not_, g10,
        calm, ?_, ?_, g14⟩
      · simpa [carry, last] using g4
      · simp only [carry, last, ite_false, g5]
        rw [ite_eq_right (by omega)]
      · simpa [carry, last] using g12
      · simpa [carry, last] using g13
  | appended messages tokens =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    apply good_grow w h _ _ _ p.2 (scan_notices _) (notice_free _) <;> simp_all
  | boundary steers tokens logged => exact good_boundary w h steers tokens logged owed _ _ stepped
  | overflow =>
    simp only [_root_.step] at stepped
    split at stepped
    next p =>
      split at stepped <;> cases stepped
      · exact good_abandon w h (complete (by simp [p])) _ w.core.recovered
      next more =>
      simp only [not_or, Nat.not_le] at more
      have calm : w.core.foreign = false := by
        cases f : w.core.foreign
        · rfl
        · exact absurd p (h.foreign f).2
      obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
      have same : Good { w with core := { w.core with recovered := true } } :=
        ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩
      have := good_start _ same .recovery 0 w.batch (complete (by simp [p])) more.2 (fun _ => calm)
      exact this
    · cases stepped
  | summarized z =>
    simp only [_root_.step] at stepped
    split at stepped
    · cases stepped; exact h
    next p =>
    simp only [not_or, Decidable.not_not] at p
    split at stepped
    · cases stepped; exact good_commit w h p.1 z _
    · split at stepped <;> cases stepped
      · apply good_grow w h _ _ _ (complete (by simp [p])) (scan_steers _) (steer_free _) <;>
          simp_all
        omega
      · exact good_abandon w h (complete (by simp [p])) _ w.core.recovered
  | failed =>
    simp only [_root_.step] at stepped
    split at stepped
    · cases stepped; exact h
    next p =>
    simp only [Decidable.not_not] at p
    split at stepped <;> cases stepped
    · obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
      exact ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, fun _ _ => rfl, g11, g12, g13, g14⟩
    · exact good_abandon w h (complete (by simp [p])) _ w.core.recovered
  | cancelled =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    · exact h
    next p =>
    simp only [Decidable.not_not] at p
    exact good_abandon w h (complete (by simp [p])) _ w.core.recovered
  | compact =>
    simp only [_root_.step] at stepped
    split at stepped
    · cases stepped; exact h
    next p =>
    simp only [Decidable.not_not] at p
    split at stepped <;> cases stepped
    · exact h
    next more =>
    have := good_start w h .manual 0 w.batch (complete (by simp [p])) (by simp; omega) (by simp)
    simp only [ite_true] at this
    exact this
  | ended =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    simp [owes] at owed
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    refine ⟨g1, g2, by simp only; omega, g4, ?_, by simp, fun _ => ?_, by simp, by simp, by simp,
      fun f => ⟨(g11 f).1, by simp⟩, g12, g13, g14⟩
    · simpa [owed, carry] using g5
    · exact idle (by rcases p with p | p <;> simp [p])
  | stored =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    exact ⟨g1, g2, by simp only; omega, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩
  | switched foreign =>
    simp only [_root_.step] at stepped
    split at stepped <;> cases stepped
    next p =>
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    have calm : w.core.phase ≠ .compacting := by simp [p.1]
    refine ⟨g1, g2, g3, g4, g5, g6, g7, fun c => absurd c calm, fun c => absurd c calm, g10, ?_,
      g12, g13, g14⟩
    exact fun f => ⟨p.2 f, by simp [p.1]⟩
  | settings threshold provider =>
    cases stepped
    obtain ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩ := h
    exact ⟨g1, g2, g3, g4, g5, g6, g7, g8, g9, g10, g11, g12, g13, g14⟩

theorem good_run (es : List Event) (w next : World) (h : Good w) (is : w.run es = some next) :
    Good next := by
  induction es generalizing w with
  | nil => cases is; exact h
  | cons e es ih =>
    simp only [World.run, Option.bind_eq_some_iff] at is
    obtain ⟨middle, one, rest⟩ := is
    exact ih middle (good_step w middle e h one) rest

/-! ## The laws of one step -/

/-- C1: a compaction starts with every call answered and at least one message before its cut that
no readable summary holds. -/
theorem starts_at_boundary (w : World) (h : Good w) (e : Event) (next : State)
    (cut steers : Nat) (mode : Mode) (asking : Asking)
    (is : step w.core e = some (next, .compact cut mode asking steers)) :
    w.core.phase ≠ .compacting ∧ w.core.opened = 0 ∧ cut ≤ w.history.length ∧
      floor w.core < cut ∧ (mode = .recovery → asking = .local) := by
  have complete := complete_unless_tools w h
  have := h.anchor
  have := h.len
  have ahead (f : w.core.foreign = true) : floor w.core < w.core.anchor := by
    have := h.after (h.foreign f).1
    simp [floor, f]; omega
  cases e <;> simp only [step, boundary] at is
  all_goals (repeat' split at is) <;> simp_all [start, call, commit, forgo, abandon]
  all_goals
    intro r
    obtain ⟨_, _, m, _⟩ := is
    subst r
    cases m

/-- C3: neither side of the cut holds a call without its results or results without their call. -/
theorem cut_keeps_pairs (w : World) (h : Good w) (p : w.core.phase = .compacting) :
    scan 0 (w.history.take w.core.cut) = some 0 ∧ scan 0 (w.history.drop w.core.cut) = some 0 := by
  have paired := h.paired
  simp only [complete_unless_tools w h (by simp [p]), ite_true] at paired
  have before : scan 0 (w.history.take w.core.cut) = some 0 := by
    rw [(h.cut p).1]
    split
    · rw [h.len, List.take_length]; exact paired
    · exact h.before
  exact ⟨before, by rw [scan_drop _ _ before, paired]⟩

/-- C3, C18, C20: every request holds each reply's results right after it, and no block at its head
that its model cannot read. -/
theorem requests_are_whole (w : World) (h : Good w) (p : w.core.phase = .call) :
    scan 0 w.history = some 0 ∧ w.core.foreign = false := by
  have paired := h.paired
  simp only [complete_unless_tools w h (by simp [p]), ite_true] at paired
  refine ⟨paired, ?_⟩
  cases f : w.core.foreign
  · rfl
  · exact absurd p (h.foreign f).2

/-- C2, C4, C11: what a running compaction may do to history. A commit puts the summary before
every message from the cut on and the steers after them. A discard adds the steers. Anything else
leaves history as it was. -/
theorem compaction_history (w next : World) (e : Event) (p : w.core.phase = .compacting)
    (is : w.step e = some next) :
    next.history = w.history ∨
      (∃ z, e = .summarized z) ∧
        (next.history = .summary :: w.history.drop w.core.cut ++
            List.replicate w.core.held .steer ∨
          next.history = w.history ++ List.replicate w.core.held .steer) := by
  unfold World.step at is
  split at is
  · cases is
  split at is
  · cases is
  next core plan stepped =>
  cases is
  cases e <;> simp only [step, boundary, p] at stepped
  all_goals (repeat' split at stepped) <;>
    simp_all [carry, pack, commit, forgo, abandon] <;>
    (try obtain ⟨_, rfl⟩ := stepped) <;> simp_all

/-- C7, C8, C10: an automatic compaction is due, follows a reply, and is no third rapid one. -/
theorem auto_is_due (s next : State) (steers tokens cut held : Nat) (asking : Asking)
    (is : step s (.boundary steers tokens .none) = some (next, .compact cut .auto asking held)) :
    s.fresh = false ∧ ¬(2 ≤ s.rapid ∧ s.rounds < 3) ∧
      ∃ t, s.threshold = some t ∧ t ≤ sat (s.estimate + tokens) := by
  simp only [step, boundary] at is
  split at is
  · simp at is
  split at is
  · simp [start] at is
  split at is
  · next d =>
    clear is
    simp only [Bool.and_eq_true, allowed, due] at d
    obtain ⟨⟨d, f⟩, _⟩ := d
    refine ⟨by simpa using f.1, by have := f.2; simp at this; omega, ?_⟩
    cases t : s.threshold <;> simp [t] at d ⊢
    exact d
  · simp [call] at is

/-- C10: a call goes out at or above the threshold only while C7 or C8 holds a compaction back, or
with nothing to summarize. -/
theorem call_is_not_due (s next : State) (steers tokens sent : Nat)
    (is : step s (.boundary steers tokens .none) = some (next, .call sent)) :
    s.foreign = false ∧ sent = steers ∧
      ((∀ t, s.threshold = some t → next.estimate < t) ∨ s.fresh = true ∨
        (2 ≤ s.rapid ∧ s.rounds < 3) ∨ s.anchor ≤ floor s) := by
  simp only [step, boundary] at is
  (repeat' split at is) <;> simp_all [start, call]
  next d =>
  obtain ⟨rfl, _⟩ := is
  cases f : s.fresh <;> simp_all [allowed]
  by_cases more : s.anchor ≤ floor s
  · simp [more]
  by_cases rapid : 2 ≤ s.rapid ∧ s.rounds < 3
  · simp [rapid]
  left
  intro t some_
  simp [due, some_] at d
  exact Nat.lt_of_not_le fun over => by have := d over; omega

/-- C19: a local summary commits outside a switch only when it is smaller than what it replaces. -/
theorem commit_shrinks (s next : State) (z : Summary) (cut steers : Nat) (block : Bool)
    (is : step s (.summarized z) = some (next, .commit cut steers block)) :
    s.asking = .provider ∨ s.mode = .switch_model ∨ z.summary < z.replaced := by
  simp only [step] at is
  (repeat' split at is) <;> simp_all [commit, forgo, abandon]
  next p =>
  simp [shrinks] at p
  exact or_assoc.1 p

/-- C19: the estimate of the request falls by what a smaller summary saves, whatever else the
request holds. -/
theorem smaller_summary_smaller_request (summary replaced rest : Nat) (less : summary < replaced) :
    summary + rest < replaced + rest := by omega

/-- C15, C16: a running compaction whose records are stored leaves its phase at its summary, at a
cancel and at a failed local summary. A failed block changes nothing except how it asks. -/
theorem compaction_ends (s : State) (p : s.phase = .compacting) (all : s.stored = s.made) :
    (∀ z next plan, step s (.summarized z) = some (next, plan) → next.phase ≠ .compacting) ∧
      (∀ next plan, step s .cancelled = some (next, plan) → next.phase = .idle) ∧
      (s.asking = .local → step s .failed = some (abandon s)) ∧
      (s.asking = .provider → step s .failed = some ({ s with asking := .local }, .local)) := by
  refine ⟨fun z next plan is => ?_, fun next plan is => ?_, fun a => ?_, fun a => ?_⟩
  · simp only [step, p, all] at is
    simp at is
    (repeat' split at is) <;> simp only [commit, forgo, abandon] at is <;> cases is <;> simp
    split <;> simp
  · simp [step, p, abandon] at is
    rw [← is.1]
  · simp [step, p, a]
  · simp [step, p, a]

/-- J3: a summary that arrives before its intent is stored is not this compaction's. -/
theorem early_summary_ignored (s : State) (z : Summary) (early : s.stored < s.made) :
    step s (.summarized z) = some (s, .none) := by
  simp [step, early]

/-- A manual compaction during a turn is refused and changes nothing. -/
theorem busy_changes_nothing (s : State) (p : s.phase ≠ .idle) :
    step s .compact = some (s, .busy) := by
  simp [step, p]

/-! ## The laws of a run -/

/-- The sum of `f` over the steps that `es` takes from `s`. -/
def count (f : State → Event → Plan → Nat) (s : State) : List Event → Nat
  | [] => 0
  | e :: es =>
    match step s e with
    | .none => 0
    | some (next, plan) => f s e plan + count f next es

/-- Bounds what a run spends by what it earns: `rank` falls by each cost and rises by at most each
gain, in every state that keeps `keeps` and for every event that `live` admits. -/
theorem count_bound (keeps : State → Prop) (live : Event → Prop) (rank : State → Nat)
    (cost gain : State → Event → Plan → Nat)
    (one : ∀ s e next plan, keeps s → live e → step s e = some (next, plan) →
      keeps next ∧ cost s e plan + rank next ≤ rank s + gain s e plan)
    (es : List Event) (s : State) (h : keeps s) (all : ∀ e ∈ es, live e) :
    count cost s es ≤ rank s + count gain s es := by
  induction es generalizing s with
  | nil => simp [count]
  | cons e es ih =>
    unfold count
    split
    · omega
    · next next plan stepped =>
      obtain ⟨kept, less⟩ := one s e next plan h (all e (by simp)) stepped
      have := ih next kept fun e m => all e (by simp [m])
      omega

def commits (mode : Mode) (s : State) (_ : Event) (p : Plan) : Nat :=
  match p with
  | .commit _ _ _ => if s.mode = mode then 1 else 0
  | _ => 0

def replies (_ : State) (e : Event) (_ : Plan) : Nat :=
  match e with
  | .reply _ _ _ => 1
  | _ => 0

/-- What automatic commits spend and what earns them again. -/
def spent (s : State) (e : Event) (p : Plan) : Nat := 2 * commits .auto s e p

def earned (s : State) (e : Event) (p : Plan) : Nat :=
  replies s e p + 2 * commits .manual s e p + 2 * commits .switch_model s e p +
    commits .recovery s e p

/-- An event outside a resumed turn's replay, where the core chooses for itself. -/
def fresh_choice : Event → Prop
  | .boundary _ _ logged => logged = .none
  | _ => True

/-- The commits a state still allows, in halves: each reply allows a half more. -/
def credit (rapid rounds : Nat) : Nat :=
  match rapid, rounds with
  | 0, 0 => 2
  | 0, _ => 3
  | 1, 0 => 1
  | 1, 1 | 1, 2 => 2
  | 1, _ => 3
  | _, n => min n 3

structure Counted (s : State) : Prop where
  rapid : s.rapid ≤ 2
  rounds : s.rounds ≤ 3
  fresh : s.rounds = 0 → s.fresh = true
  auto : s.phase = .compacting → s.mode = .auto →
    s.fresh = false ∧ ¬(2 ≤ s.rapid ∧ s.rounds < 3)

theorem credit_reply (rapid rounds : Nat) (h1 : rapid ≤ 2) (h2 : rounds ≤ 3) :
    credit rapid (min (rounds + 1) 3) ≤ credit rapid rounds + 1 := by
  have : rapid = 0 ∨ rapid = 1 ∨ rapid = 2 := by omega
  have : rounds = 0 ∨ rounds = 1 ∨ rounds = 2 ∨ rounds = 3 := by omega
  rcases ‹rapid = 0 ∨ _› with a | a | a <;> rcases this with b | b | b | b <;> simp [a, b, credit]

theorem credit_commit (s : State) (rapid : s.rapid ≤ 2) (rounds : s.rounds ≤ 3)
    (fresh : s.rounds = 0 → s.fresh = true)
    (auto : s.mode = .auto → s.fresh = false ∧ ¬(2 ≤ s.rapid ∧ s.rounds < 3)) :
    (if s.mode = .auto then 2 else 0) + credit (nextRapid s) 0 ≤
      credit s.rapid s.rounds + (if s.mode = .manual ∨ s.mode = .switch_model then 2 else 0) +
        (if s.mode = .recovery then 1 else 0) := by
  cases m : s.mode <;> simp [nextRapid, m, credit]
  have started := auto m
  have some_ : s.rounds ≠ 0 := fun z => by simp [fresh z] at started
  have : s.rapid = 0 ∨ s.rapid = 1 ∨ s.rapid = 2 := by omega
  have : s.rounds = 1 ∨ s.rounds = 2 ∨ s.rounds = 3 := by omega
  rcases ‹s.rapid = 0 ∨ _› with a | a | a <;> rcases this with b | b | b <;>
    simp [a, b] at started ⊢

theorem counted_step (s : State) (e : Event) (next : State) (plan : Plan) (h : Counted s)
    (live : fresh_choice e) (is : step s e = some (next, plan)) :
    Counted next ∧ spent s e plan + credit next.rapid next.rounds ≤
      credit s.rapid s.rounds + earned s e plan := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  cases e with
  | reply calls tokens message =>
    simp only [step] at is
    split at is <;> cases is
    refine ⟨⟨h1, by simp only; omega, by simp only; omega, by simp⟩, ?_⟩
    simpa [spent, earned, commits, replies] using
      credit_reply s.rapid s.rounds h1 h2
  | summarized z =>
    simp only [step] at is
    split at is
    · cases is
      exact ⟨⟨h1, h2, h3, h4⟩, by simp [spent, earned, commits, replies]⟩
    next p =>
    simp only [not_or, Decidable.not_not] at p
    split at is
    · cases is
      refine ⟨⟨?_, by simp, by simp, ?_⟩, ?_⟩
      · simp only [nextRapid]
        repeat' split
        all_goals omega
      · simp only
        split <;> simp
      · have := credit_commit s h1 h2 h3 (h4 p.1)
        simp only [spent, earned, commits, replies] at this ⊢
        cases m : s.mode <;> simp [m] at this ⊢ <;> omega
    · split at is <;> cases is
      · exact ⟨⟨h1, h2, by simp, by simp⟩,
          by simp [spent, earned, commits, replies]⟩
      · exact ⟨⟨h1, h2, h3, by simp⟩,
          by simp [spent, earned, commits, replies]⟩
  | boundary steers tokens logged =>
    simp only [fresh_choice] at live
    subst live
    by_cases auto : ∃ cut asking held, plan = .compact cut .auto asking held
    · obtain ⟨cut, asking, held, rfl⟩ := auto
      have due := auto_is_due s next steers tokens cut held asking is
      simp only [step, boundary] at is
      (repeat' split at is) <;> cases is
      exact ⟨⟨h1, h2, h3, fun _ _ => ⟨due.1, due.2.1⟩⟩,
        by simp [spent, earned, commits, replies]⟩
    · simp only [step, boundary] at is
      (repeat' split at is) <;> cases is <;> try (exact absurd ⟨_, _, _, rfl⟩ auto)
      all_goals
        refine ⟨⟨h1, h2, h3, ?_⟩, by simp [spent, earned, commits, replies]⟩
        simp_all
  | _ =>
    simp only [step] at is
    (repeat' split at is) <;> cases is
    all_goals
      refine ⟨⟨h1, h2, h3, ?_⟩, by simp [spent, earned, commits, replies]⟩
      simp_all

/-- C8: with n replies, a session commits at most (n + 3) / 2 automatic compactions. A manual or a
switch compaction allows one more, and a recovery half of one. -/
theorem auto_commits_bounded (es : List Event) (s : State) (h : Counted s)
    (live : ∀ e ∈ es, fresh_choice e) :
    count spent s es ≤ 3 + count earned s es := by
  have := count_bound Counted fresh_choice (fun s => credit s.rapid s.rounds) spent earned
    counted_step es s h live
  have : credit s.rapid s.rounds ≤ 3 := by
    obtain ⟨h1, h2, _, _⟩ := h
    unfold credit
    split <;> omega
  omega

/-- The bound is exact: four replies allow three automatic compactions, one between the first two
and three before the next. -/
theorem three_in_four :
    let ready : State := { phase := .tools, len := 3, anchor := 2, threshold := some 0 }
    let small : Summary := { tokens := 0, summary := 0, replaced := 1, held := 0 }
    let compaction : List Event := [.boundary 0 0 .none, .stored, .summarized small, .stored]
    let round : List Event := [.boundary 0 0 .none, .reply 0 0 true, .stored]
    let es := compaction ++ round ++ compaction ++ round ++ round ++ round ++ compaction
    count (commits .auto) ready es = 3 ∧ count replies ready es = 4 := by
  decide

/-! ### Other counts -/

/-- The starts of a compaction for which `mode` holds. -/
def starts (mode : Mode → Bool) (_ : State) (_ : Event) (p : Plan) : Nat :=
  match p with
  | .compact _ m _ _ => if mode m then 1 else 0
  | _ => 0

def prompts (_ : State) (e : Event) (_ : Plan) : Nat :=
  match e with
  | .prompt _ => 1
  | _ => 0

/-- C9: a turn recovers at most once, so a session never recovers more often than it is asked. -/
theorem recoveries_bounded (es : List Event) (s : State) :
    count (starts (· == .recovery)) s es ≤
      (if s.recovered then 0 else 1) + count prompts s es := by
  refine count_bound (fun _ => True) (fun _ => True) (fun s => if s.recovered then 0 else 1) _ _
    ?_ es s trivial (by simp)
  intro s e next plan _ _ is
  refine ⟨trivial, ?_⟩
  cases e <;> simp only [step, boundary] at is
  all_goals (repeat' split at is) <;> cases is <;>
    simp_all [starts, prompts] <;> (repeat' split) <;> simp_all

/-- The summary calls that a step asks for. -/
def asks (_ : State) (_ : Event) (p : Plan) : Nat :=
  match p with
  | .compact _ _ _ _ | .local => 1
  | _ => 0

/-- C16: a compaction asks for a summary at most twice, first the provider and then the model. -/
theorem asks_bounded (es : List Event) (s : State) (calm : s.phase ≠ .compacting) :
    count asks s es ≤ count (fun s e p => 2 * starts (fun _ => true) s e p) s es := by
  have := count_bound (fun _ => True) (fun _ => True)
    (fun s => if s.phase = .compacting ∧ s.asking = .provider then 1 else 0) asks
    (fun s e p => 2 * starts (fun _ => true) s e p) ?_ es s trivial (by simp)
  · simpa [calm] using this
  intro s e next plan _ _ is
  refine ⟨trivial, ?_⟩
  cases e <;> simp only [step, boundary] at is
  all_goals (repeat' split at is) <;> cases is <;>
    simp_all [starts, asks] <;> (repeat' split) <;> simp_all

/-- Whether a step ends an automatic compaction and goes on, with its summary or without it. -/
def settles (s : State) (_ : Event) (p : Plan) : Nat :=
  match p with
  | .commit _ _ _ | .discard _ => if s.mode = .auto then 1 else 0
  | _ => 0

/-- C7: a session settles at most one automatic compaction more than it has replies. A summary that
never shrinks therefore costs one call for each reply and starts no loop. -/
theorem settled_bounded (es : List Event) (s : State) (calm : s.phase ≠ .compacting)
    (live : ∀ e ∈ es, fresh_choice e) :
    count settles s es ≤ 1 + count replies s es := by
  have := count_bound
    (fun s => s.phase = .compacting → s.mode = .auto → s.fresh = false) fresh_choice
    (fun s => if s.fresh then 0 else 1) settles replies ?_ es s (fun c => absurd c calm) live
  · split at this <;> omega
  intro s e next plan h live is
  cases e with
  | boundary steers tokens logged =>
    simp only [fresh_choice] at live
    subst live
    by_cases auto : ∃ cut asking held, plan = .compact cut .auto asking held
    · obtain ⟨cut, asking, held, rfl⟩ := auto
      have due := auto_is_due s next steers tokens cut held asking is
      simp only [step, boundary] at is
      (repeat' split at is) <;> cases is
      exact ⟨fun _ _ => due.1, by simp [settles, replies]⟩
    · simp only [step, boundary] at is
      (repeat' split at is) <;> cases is <;> try (exact absurd ⟨_, _, _, rfl⟩ auto)
      all_goals simp_all [settles, replies]
  | _ =>
    simp only [step] at is
    (repeat' split at is) <;> cases is <;> simp_all [settles, replies] <;> (repeat' split) <;>
      simp_all

/-! ## The threshold -/

/-- C10: a threshold never passes the window. -/
theorem threshold_in_window (window : Nat) (limit : Option Nat) (rule : Rule) :
    threshold window limit rule ≤ window := by
  cases rule <;> cases limit <;> simp [threshold] <;> (try split) <;> omega

/-- The two divisions of the Zig code give the exact percentage, so they round once. -/
theorem threshold_exact (window : Nat) :
    threshold window .none .codex = window * 90 / 100 ∧
      threshold window .none .generic = window * 80 / 100 ∧
      threshold window .none .claude =
        if window ≤ 33000 then window * 95 / 100 else window - 33000 := by
  refine ⟨?_, ?_, ?_⟩ <;> simp [threshold] <;> (try split) <;> omega

/-- The products and the sum fit a `u64` for every window that does. -/
theorem threshold_fits (window : Nat) (u64 : window < 2 ^ 64) :
    window / 10 * 9 + 9 * 9 < 2 ^ 64 ∧ window / 100 * 95 + 99 * 95 < 2 ^ 64 ∧
      window / 100 * 80 + 99 * 80 < 2 ^ 64 := by
  omega

/-! ## The executable model

`lean --run Compaction.lean CASES` reads one case per line. `T` asks for a threshold, `P` packs a
history of numbers, and `S` runs the core from its start through the events that follow. It prints
one line per case, and `tests/labs/compaction_model_lab.zig` compares them with the Zig core's. -/

def bit (b : Bool) : String := if b then "1" else "0"

/-- A constructor's name, without its namespace. -/
def name (shown : String) : String := (shown.splitOn ".").getLast!

def parseLogged : String → Option Logged
  | "none" => some .none
  | "call" => some .call
  | "compact" => some .compact
  | _ => .none

/-- An event is its name and its numbers, joined by colons, with `-` for no threshold. -/
def parseEvent (t : String) : Option Event :=
  let parts := t.splitOn ":"
  let n (i : Nat) : Option Nat := (parts[i]?).bind String.toNat?
  match parts.head! with
  | "prompt" => return .prompt (← n 1)
  | "reply" => return .reply (← n 1) (← n 2) ((← n 3) == 1)
  | "result" => return .result (← n 1)
  | "appended" => return .appended (← n 1) (← n 2)
  | "boundary" => return .boundary (← n 1) (← n 2) (← (parts[3]?).bind parseLogged)
  | "overflow" => some .overflow
  | "summarized" => return .summarized ⟨← n 1, ← n 2, ← n 3, ← n 4⟩
  | "failed" => some .failed
  | "cancelled" => some .cancelled
  | "compact" => some .compact
  | "end" => some .ended
  | "stored" => some .stored
  | "switched" => return .switched ((← n 1) == 1)
  | "settings" => return .settings (n 1) ((← n 2) == 1)
  | _ => .none

def render (s : State) (p : Plan) : String :=
  let asking (a : Asking) := if a = .provider then "provider" else "local"
  let plan := match p with
    | .none => "none"
    | .call steers => s!"call:{steers}"
    | .compact cut mode a steers => s!"compact:{cut}:{name (reprStr mode)}:{asking a}:{steers}"
    | .local => "local"
    | .commit cut steers block => s!"commit:{cut}:{steers}:{bit block}"
    | .discard steers => s!"discard:{steers}"
    | .fail => "fail"
    | .busy => "busy"
  let flags := bit s.summary ++ bit s.fresh ++ bit s.recovered ++ bit s.foreign
  s!"{name (reprStr s.phase)},{name (reprStr s.mode)},{asking s.asking},{flags},{s.opened}," ++
    s!"{s.held},{s.rapid},{s.rounds},{s.len},{s.anchor},{s.cut},{s.made},{s.stored}," ++
    s!"{s.estimate},{plan}"

def answerRun (tokens : List String) : String := Id.run do
  let mut s : State := {}
  let mut out := ""
  for token in tokens do
    let some event := parseEvent token | return s!"bad event {token}"
    let some (next, plan) := step s event | return s!"{out}refused {token}"
    s := next
    out := out ++ render s plan ++ " "
  return out

def answer (line : String) : String :=
  match (line.splitOn " ").filter (· ≠ "") with
  | ["T", window, limit, rule] =>
    let rule := if rule == "claude" then .claude else if rule == "codex" then .codex else .generic
    toString (threshold window.toNat! limit.toNat? rule)
  | "P" :: cut :: history => " ".intercalate (pack String history cut.toNat! "S")
  | "S" :: events => answerRun events
  | _ => ""

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Compaction.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
