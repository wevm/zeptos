/-
The attempts of one model call, for every seed, call index, Retry-After and sequence of failures.
`Retry.tla` model-checks the laws for a few seeds, indices and Retry-After values. This file proves
them for all, in core Lean with no library.

`step` is `step` of `src/core/retry.zig`, rule for rule, in `Nat`. The Zig code computes in `u64`
and saturates where a server's Retry-After could overflow. `sat` stands at the same places, and
`no_overflow` shows that no other operation passes 2^64 - 1. `Good` bounds the time waited by the
waits made, so a call waits at most 1,140 s (`waits_bounded`), a bound that one run reaches
(`worst_wait`). Waits for a network count apart and total at most an hour (`offline_bounded`).
`tests/labs/retry_model_lab.zig` compares `step` here with the Zig code.
-/

inductive Kind where
  | rejected | server | unavailable | throttled | stream_throttled | timeout | offline
  deriving DecidableEq, Repr

inductive Phase where
  | idle | sending | waiting | completed | failed | cancelled
  deriving DecidableEq, Repr

inductive Reason where
  | none | rejected | attempts | wait_too_long | throttled_wait | patience | stalled_twice
  | offline
  deriving DecidableEq, Repr

structure Failure where
  kind : Kind
  retryAfter : Option Nat := .none
  opened : Bool := false
  deriving DecidableEq

inductive Event where
  | start | succeeded | failed (failure : Failure) | timer | cancel
  deriving DecidableEq

/-- What never changes in a call: tools off, its index in the turn and the session's seed. -/
structure Call where
  toolsOff : Bool
  index : Nat
  seed : Nat

structure State where
  phase : Phase := .idle
  attempt : Nat := 0
  waited : Nat := 0
  /-- The waits for a network, and their milliseconds in all. -/
  offlineWaits : Nat := 0
  offlineMs : Nat := 0
  stalled : Bool := false
  reason : Reason := .none
  deriving DecidableEq

structure Wait where
  attempt : Nat
  next : Nat
  max : Nat
  delay : Nat
  asked : Bool
  throttled : Bool
  deriving DecidableEq

inductive Plan where
  | none | send (attempt : Nat) | wait (w : Wait) | ended (phase : Phase) (reason : Reason)
  deriving DecidableEq

def Phase.terminal : Phase → Bool
  | .completed | .failed | .cancelled => true
  | _ => false

/-- The largest `u64`, where the Zig code's `+|` and `*|` stop. -/
def top : Nat := 2 ^ 64 - 1

def sat (n : Nat) : Nat := min n top

def limit (toolsOff : Bool) : Nat := if toolsOff then 3 else 11

/-- The percentage that spreads every wait, from 100 to 125. -/
def jitter (c : Call) (n : Nat) : Nat := 100 + (c.seed + c.index * 31 + n * 17) % 26

def backoff (c : Call) (n : Nat) : Nat := min (500 * 2 ^ (n - 1)) 32000 * jitter c n / 100

/-- A Retry-After with the jitter above it, which stops at 60 s for a plain wait. -/
def hinted (after jitter : Nat) (patient : Bool) : Nat :=
  let spread := sat (sat (after / 100 * jitter) + after % 100 * jitter / 100)
  if patient then spread else min spread (max after 60000)

/-- A patient wait's share of the patience left. -/
def share (waited left : Nat) : Nat := (600000 - waited) / 2 ^ left

def Failure.patient (c : Call) (f : Failure) : Bool :=
  !f.opened && !c.toolsOff && (f.kind == .unavailable || f.kind == .throttled)

def Failure.throttled (c : Call) (f : Failure) : Bool :=
  !c.toolsOff && (f.kind == .throttled || f.kind == .stream_throttled)

/-- The attempts that a failure allows its call. -/
def Failure.attempts (c : Call) (f : Failure) : Nat :=
  if f.throttled c then 10 else limit c.toolsOff

def delay (c : Call) (s : State) (f : Failure) : Nat :=
  let j := jitter c s.attempt
  let plain := match f.retryAfter with
    | .none => backoff c s.attempt
    | some after => max (hinted after j (f.patient c)) (backoff c s.attempt)
  if f.patient c then max plain (share s.waited (f.attempts c - s.attempt) * j / 100) else plain

def verdict (c : Call) (s : State) (f : Failure) : Reason :=
  if f.kind = .rejected then .rejected
  else if f.patient c then
    if f.attempts c ≤ s.attempt then .attempts
    else if 600000 < sat (s.waited + delay c s f) then .patience
    else .none
  else if f.kind = .timeout ∧ s.stalled then .stalled_twice
  else if f.attempts c ≤ s.attempt then .attempts
  else if 60000 < delay c s f then .wait_too_long
  else if f.throttled c ∧ 180000 < sat (s.waited + delay c s f) then .throttled_wait
  else .none

def send (s : State) : State × Plan :=
  ({ s with phase := .sending, attempt := s.attempt + 1 }, .send (s.attempt + 1))

def finish (s : State) (phase : Phase) (reason : Reason) : State × Plan :=
  ({ s with phase, reason }, .ended phase reason)

def fail (c : Call) (s : State) (f : Failure) : State × Plan :=
  let marked := { s with stalled := s.stalled || f.kind == .timeout }
  if verdict c s f = .none then
    ({ marked with phase := .waiting, waited := sat (s.waited + delay c s f) },
      .wait {
        attempt := s.attempt
        next := s.attempt + 1
        max := f.attempts c
        delay := delay c s f
        asked := f.retryAfter.isSome
        throttled := f.throttled c })
  else finish marked .failed (verdict c s f)

/-- R13: the next wait for a network, which ends with the call's hour. -/
def offlineDelay (c : Call) (s : State) : Nat :=
  min (backoff c (s.offlineWaits + 1)) (3600000 - s.offlineMs)

/-- R13: the request never left the machine, so its attempt goes back. -/
def failOffline (c : Call) (s : State) : State × Plan :=
  if s.offlineMs < 3600000 then
    ({ s with
        phase := .waiting
        attempt := s.attempt - 1
        offlineWaits := s.offlineWaits + 1
        offlineMs := s.offlineMs + offlineDelay c s },
      .wait {
        attempt := s.attempt
        next := s.attempt
        max := limit c.toolsOff
        delay := offlineDelay c s
        asked := false
        throttled := false })
  else finish s .failed .offline

def step (c : Call) (s : State) (e : Event) : State × Plan :=
  match s.phase, e with
  | .idle, .start => send s
  | .sending, .succeeded => finish s .completed .none
  | .sending, .failed f => if f.kind = .offline then failOffline c s else fail c s f
  | .waiting, .timer => send s
  | .idle, .cancel | .sending, .cancel | .waiting, .cancel => finish s .cancelled .none
  | _, _ => (s, .none)

/-- The state after `es`, from `s`. -/
def run (c : Call) (s : State) : List Event → State
  | [] => s
  | e :: es => run c (step c s e).1 es

/-! ## The jitter and the wait -/

/-- R3: the jitter adds at most a quarter and takes nothing. -/
theorem jitter_range (c : Call) (n : Nat) : 100 ≤ jitter c n ∧ jitter c n ≤ 125 := by
  unfold jitter; omega

/-- R3: the attempts of one call draw different percentages. -/
theorem jitter_differs (c : Call) (m n : Nat) (less : m < n) (few : n < m + 26) :
    jitter c m ≠ jitter c n := by
  unfold jitter; omega

/-- R3: two sessions separate at every attempt unless their seeds are equal modulo 26. -/
theorem seeds_separate (a b : Call) (same : a.index = b.index) (n : Nat) :
    jitter a n = jitter b n ↔ a.seed % 26 = b.seed % 26 := by
  unfold jitter; rw [same]; omega

theorem spread_exact (after j : Nat) : after / 100 * j + after % 100 * j / 100 = after * j / 100 := by
  have : after * j = 100 * (after / 100 * j) + after % 100 * j := by
    conv => lhs; rw [← Nat.div_add_mod after 100, Nat.add_mul, Nat.mul_assoc]
  omega

/-- The spread as the Zig code computes it is the exact one, stopped at the largest `u64`. -/
theorem hinted_exact (after j : Nat) :
    sat (sat (after / 100 * j) + after % 100 * j / 100) = sat (after * j / 100) := by
  rw [← spread_exact after j]
  unfold sat
  omega

/-- R3: the jittered Retry-After is never below the server's value. -/
theorem hinted_over (after j : Nat) (patient : Bool) (u64 : after ≤ top) (low : 100 ≤ j) :
    after ≤ hinted after j patient := by
  have : after ≤ after * j / 100 := by
    rw [Nat.le_div_iff_mul_le (by omega)]
    exact Nat.mul_le_mul_left after low
  unfold hinted
  simp only [hinted_exact]
  unfold sat
  split <;> omega

/-- R3: no wait undercuts the server's Retry-After, whatever failed. -/
theorem never_undercuts (c : Call) (s : State) (f : Failure) (after : Nat)
    (asked : f.retryAfter = some after) (u64 : after ≤ top) : after ≤ delay c s f := by
  have := hinted_over after (jitter c s.attempt) (f.patient c) u64 (jitter_range c _).1
  unfold delay
  simp only [asked]
  split <;> omega

/-- R3: every wait is at least the jittered backoff, and a patient one its jittered share. -/
theorem follows_schedule (c : Call) (s : State) (f : Failure) :
    backoff c s.attempt ≤ delay c s f ∧
      (f.patient c = true →
        share s.waited (f.attempts c - s.attempt) * jitter c s.attempt / 100 ≤ delay c s f) := by
  unfold delay
  cases f.retryAfter <;> simp only <;> split <;> simp_all <;> omega

/-- R4: the jitter alone never ends a call that the server's own value would not. -/
theorem jitter_never_ends (c : Call) (after j : Nat) (n : Nat) (fits : after ≤ 60000) :
    max (hinted after j false) (backoff c n) ≤ 60000 := by
  have := jitter_range c n
  have back : backoff c n ≤ 40000 := by
    unfold backoff
    have h1 : min (500 * 2 ^ (n - 1)) 32000 ≤ 32000 := Nat.min_le_right _ _
    have h2 := Nat.mul_le_mul h1 this.2
    omega
  unfold hinted
  simp
  omega

/-- R13: a wait for a network takes at least 32 s after the sixth, before its last one. -/
theorem backoff_range (c : Call) (n : Nat) :
    1 ≤ backoff c n ∧ backoff c n ≤ 40000 ∧ (7 ≤ n → 32000 ≤ backoff c n) := by
  have j := jitter_range c n
  have low : 1 ≤ 2 ^ (n - 1) := Nat.one_le_two_pow
  have most : min (500 * 2 ^ (n - 1)) 32000 ≤ 32000 := Nat.min_le_right _ _
  have least : 500 ≤ min (500 * 2 ^ (n - 1)) 32000 := by omega
  unfold backoff
  refine ⟨?_, ?_, fun late => ?_⟩
  · have := Nat.mul_le_mul least j.1; omega
  · have := Nat.mul_le_mul most j.2; omega
  · have : 2 ^ 6 ≤ 2 ^ (n - 1) := Nat.pow_le_pow_right (by omega) (by omega)
    have full : min (500 * 2 ^ (n - 1)) 32000 = 32000 := by omega
    rw [full]
    have := Nat.mul_le_mul_left 32000 j.1; omega

/-! ## The invariant every reachable call keeps -/

/-- The most that `w` waits add up to: the first may use the whole patience, and each one more
adds at most 60 s. -/
def budget : Nat → Nat
  | 0 => 0
  | w + 1 => 600000 + 60000 * w

structure Good (c : Call) (s : State) : Prop where
  idle : s.phase = .idle → s.attempt = 0 ∧ s.waited = 0
  begun : s.phase = .sending → 1 ≤ s.attempt
  attempts : s.attempt ≤ limit c.toolsOff
  waiting : s.phase = .waiting → s.attempt < limit c.toolsOff ∧ s.waited ≤ budget s.attempt
  sending : s.phase = .sending → s.waited ≤ budget (s.attempt - 1)
  total : s.waited ≤ budget (limit c.toolsOff - 1)
  hour : s.offlineMs ≤ 3600000
  tries : s.offlineWaits ≤ 119 ∧
    (s.offlineMs < 3600000 → 32000 * s.offlineWaits ≤ s.offlineMs + 192000)

theorem good_init (c : Call) : Good c {} := by
  constructor <;> simp

theorem limit_range (off : Bool) : 3 ≤ limit off ∧ limit off ≤ 11 := by
  cases off <;> simp [limit]

theorem budget_mono {a b : Nat} (h : a ≤ b) : budget a ≤ budget b := by
  cases a <;> cases b <;> simp_all [budget] <;> omega

theorem budget_top (c : Call) : budget (limit c.toolsOff - 1) ≤ 1140000 := by
  cases h : c.toolsOff <;> simp [limit, budget]

theorem attempts_limit (c : Call) (f : Failure) : f.attempts c ≤ limit c.toolsOff := by
  unfold Failure.attempts Failure.throttled limit
  cases c.toolsOff <;> simp
  split <;> omega

/-- What a wait means: attempts are left, and the time waited keeps its budget. -/
theorem wait_fits (c : Call) (s : State) (f : Failure) (none : verdict c s f = .none) :
    f.kind ≠ .rejected ∧ s.attempt < f.attempts c ∧
      (f.patient c = true → s.waited + delay c s f ≤ 600000) ∧
      (f.patient c = false → delay c s f ≤ 60000 ∧ ¬(f.kind = .timeout ∧ s.stalled = true) ∧
        (f.throttled c = true → s.waited + delay c s f ≤ 180000)) := by
  revert none
  unfold verdict sat top
  repeat' split
  all_goals simp_all
  all_goals first
    | omega
    | (next few => exact fun t => by have := few t; omega)

/-- R13: a wait for a network keeps the bounds on the attempts, the hour and the waits' count. -/
theorem good_offline (c : Call) (s : State) (h : Good c s) (p : s.phase = .sending) :
    Good c (failOffline c s).1 := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  have range := limit_range c.toolsOff
  have one := h2 p
  have spent := h5 p
  have back := backoff_range c (s.offlineWaits + 1)
  unfold failOffline
  split
  · next left =>
    have few := h9 left
    refine ⟨by simp, by simp, by simp; omega, fun _ => ⟨by simp; omega, by simpa using spent⟩,
      by simp, h6, by simp [offlineDelay]; omega, by simp; omega, ?_⟩
    simp only [offlineDelay]
    intro more
    by_cases late : 7 ≤ s.offlineWaits + 1
    · have := back.2.2 late; omega
    · omega
  · constructor <;> simp_all [finish] <;> omega

theorem good_step (c : Call) (s : State) (e : Event) (h : Good c s) : Good c (step c s e).1 := by
  have offline := good_offline c s h
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  have range := limit_range c.toolsOff
  unfold step
  split
  · next p =>
    have := h1 p
    constructor <;> simp_all [send, budget] <;> omega
  · next p => constructor <;> simp_all [finish]
  · next f p =>
    split
    · exact offline p
    unfold fail
    simp only
    split
    · next none =>
      obtain ⟨_, more, patient, plain⟩ := wait_fits c s f none
      have allowed := attempts_limit c f
      have one := h2 p
      have spent := h5 p
      have small : s.waited + delay c s f ≤ budget s.attempt := by
        obtain ⟨n, hn⟩ : ∃ n, s.attempt = n + 1 := ⟨s.attempt - 1, by omega⟩
        rw [hn] at spent ⊢
        cases q : f.patient c
        · have := (plain q).1
          cases n <;> simp [budget] at spent ⊢ <;> omega
        · have := patient q
          simp [budget]; omega
      have fits : sat (s.waited + delay c s f) ≤ budget s.attempt := by unfold sat; omega
      refine ⟨by simp, by simp, by simp; omega, ?_, by simp, ?_, h7, h8, h9⟩
      · intro _; exact ⟨by simp; omega, fits⟩
      · exact Nat.le_trans fits (budget_mono (by omega))
    · constructor <;> simp_all [finish]
  · next p =>
    have := h4 p
    constructor <;> simp_all [send] <;> omega
  all_goals first
    | exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩
    | (constructor <;> simp_all [finish])

theorem good_run (c : Call) (es : List Event) (s : State) (h : Good c s) :
    Good c (run c s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (good_step c s e h)

/-! ## The laws of a call -/

/-- R1: a call makes at most 11 attempts, 3 with tools off, whatever fails. -/
theorem attempts_bounded (c : Call) (es : List Event) :
    (run c {} es).attempt ≤ if c.toolsOff then 3 else 11 :=
  (good_run c es {} (good_init c)).attempts

/-- R4 and the chapter's worst case: the waits of a call total at most 1,140 s. -/
theorem waits_bounded (c : Call) (es : List Event) : (run c {} es).waited ≤ 1140000 :=
  Nat.le_trans (good_run c es {} (good_init c)).total (budget_top c)

/-- R13: the waits for a network total at most an hour, and at most 119 of them fit in it. -/
theorem offline_bounded (c : Call) (es : List Event) :
    (run c {} es).offlineMs ≤ 3600000 ∧ (run c {} es).offlineWaits ≤ 119 :=
  let good := good_run c es {} (good_init c)
  ⟨good.hour, good.tries.1⟩

/-- R13: a request that cannot leave the machine is not an attempt. The call waits at most 40 s
and sends the same attempt again, and nothing that bounds the other failures changed. -/
theorem offline_is_no_attempt (c : Call) (s : State) (h : Good c s) (p : s.phase = .sending)
    (f : Failure) (k : f.kind = .offline) (left : s.offlineMs < 3600000) :
    let next := (step c s (.failed f)).1
    (∃ w, (step c s (.failed f)).2 = .wait w ∧ 1 ≤ w.delay ∧ w.delay ≤ 40000 ∧
      w.next = s.attempt ∧ next.offlineMs = s.offlineMs + w.delay) ∧
      next.waited = s.waited ∧ next.stalled = s.stalled ∧
      (step c next .timer).2 = .send s.attempt := by
  have one := h.begun p
  have back := backoff_range c (s.offlineWaits + 1)
  simp only [step, p, k, ite_true, failOffline, left, send]
  refine ⟨⟨_, rfl, ?_, ?_, rfl, rfl⟩, trivial, trivial, ?_⟩
  · simp only [offlineDelay]; omega
  · simp only [offlineDelay]; omega
  · congr 1; omega

/-- R13: a call fails for want of a network only once its waits took the whole hour. -/
theorem offline_ends (c : Call) (s : State) (h : Good c s) (p : s.phase = .sending)
    (f : Failure) (k : f.kind = .offline) :
    (step c s (.failed f)).2 = .ended .failed .offline ↔ s.offlineMs = 3600000 := by
  have := h.hour
  simp only [step, p, k, ite_true, failOffline]
  split <;> simp [finish] <;> omega

/-- A run that waits exactly 1,140 s: a 503 whose Retry-After uses up the patience, then nine
failures that each ask for 60 s. Seed 9 makes the first jitter 100. -/
theorem worst_wait :
    let first : Failure := { kind := .unavailable, retryAfter := some 600000 }
    let next : Failure := { kind := .server, retryAfter := some 60000 }
    let round := [Event.timer, .failed next]
    (run ⟨false, 0, 9⟩ {} ([.start, .failed first] ++ round ++ round ++ round ++ round ++ round ++
      round ++ round ++ round ++ round)).waited = 1140000 := by
  decide

/-- R2: a failure that is not transient ends the call at once. -/
theorem rejected_ends (c : Call) (s : State) (f : Failure) (h : s.phase = .sending)
    (bad : f.kind = .rejected) : (step c s (.failed f)).2 = .ended .failed .rejected := by
  simp [step, h, fail, verdict, bad, finish]

/-- R3, R4, R6: the wait after a failure. The plan announces it, it is no shorter than the server
asked, and it fits the budget of its kind. -/
theorem wait_laws (c : Call) (s : State) (h : Good c s) (e : Event) (w : Wait)
    (network : ∀ f, e = .failed f → f.kind ≠ .offline)
    (waits : (step c s e).2 = .wait w) :
    ∃ f, e = .failed f ∧ s.phase = .sending ∧ f.kind ≠ .rejected ∧
      w = ⟨s.attempt, s.attempt + 1, f.attempts c, delay c s f, f.retryAfter.isSome, f.throttled c⟩ ∧
      (step c s e).1.phase = .waiting ∧ (step c s e).1.waited = s.waited + w.delay ∧
      (∀ after, f.retryAfter = some after → after ≤ top → after ≤ w.delay) ∧
      (f.patient c = true → s.waited + w.delay ≤ 600000) ∧
      (f.patient c = false → w.delay ≤ 60000) ∧
      (f.patient c = false → f.throttled c = true → s.waited + w.delay ≤ 180000) := by
  revert waits
  unfold step
  split <;> try (simp [send, finish]; done)
  next f p =>
    rw [ite_eq_right (network f rfl)]
    unfold fail
    simp only
    split
    · next none =>
      intro eq
      cases eq
      obtain ⟨transient, more, patient, plain⟩ := wait_fits c s f none
      have total := h.total
      have top_ := budget_top c
      have exact_ : sat (s.waited + delay c s f) = s.waited + delay c s f := by
        unfold sat top
        cases q : f.patient c
        · have := (plain q).1; omega
        · have := patient q; omega
      exact ⟨f, rfl, p, transient, rfl, rfl, exact_, fun a ha u => never_undercuts c s f a ha u,
        patient, fun q => (plain q).1, fun q => (plain q).2.2⟩
    · simp [finish]

/-- R5, R8: an ended call sends nothing, waits for nothing and never changes. -/
theorem ended_is_quiet (c : Call) (es : List Event) (s : State) (h : s.phase.terminal = true) :
    run c s es = s ∧ ∀ e, step c s e = (s, .none) := by
  have one : ∀ e, step c s e = (s, .none) := by
    obtain ⟨phase, attempt, waited, offlineWaits, offlineMs, stalled, reason⟩ := s
    intro e
    cases phase <;> simp [Phase.terminal] at h <;> cases e <;> simp [step]
  refine ⟨?_, one⟩
  induction es with
  | nil => rfl
  | cons e es ih => simp [run, one, ih]

/-- R5: a cancel ends any call that runs, a wait included. -/
theorem cancel_ends (c : Call) (s : State) (h : s.phase.terminal = false) :
    (step c s .cancel).1.phase = .cancelled := by
  obtain ⟨phase, attempt, waited, offlineWaits, offlineMs, stalled, reason⟩ := s
  cases phase <;> simp [Phase.terminal] at h <;> simp [step, finish]

theorem timeout_is_impatient (c : Call) (f : Failure) (t : f.kind = .timeout) :
    f.patient c = false := by
  simp [Failure.patient, t]

/-- R7, R10: a timeout is remembered whatever fails next, and the second one ends the call. -/
theorem second_timeout_ends (c : Call) (s : State) (f : Failure) (h : s.phase = .sending)
    (t : f.kind = .timeout) (before : s.stalled = true) :
    (step c s (.failed f)).2 = .ended .failed .stalled_twice := by
  simp [step, h, fail, verdict, t, before, timeout_is_impatient, finish]

theorem stall_stays (c : Call) (s : State) (e : Event) (h : s.stalled = true) :
    (step c s e).1.stalled = true := by
  unfold step failOffline fail send finish
  repeat' split
  all_goals simp_all

theorem timeout_marks (c : Call) (s : State) (f : Failure) (h : s.phase = .sending)
    (t : f.kind = .timeout) : (step c s (.failed f)).1.stalled = true := by
  simp only [step, h, fail]
  split
  · simp_all
  · split <;> simp [finish, t]

/-- The timeouts among the failures that a call takes. -/
def timeouts (c : Call) (s : State) : List Event → Nat
  | [] => 0
  | e :: es =>
    (match s.phase, e with
      | .sending, .failed f => if f.kind = .timeout then 1 else 0
      | _, _ => 0) + timeouts c (step c s e).1 es

theorem ended_times_out_no_more (c : Call) (es : List Event) (s : State)
    (h : s.phase.terminal = true) : timeouts c s es = 0 := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    unfold timeouts
    rw [(ended_is_quiet c [] s h).2 e, ih]
    cases p : s.phase <;> simp_all [Phase.terminal]

/-- R7: a call takes at most two timeouts, so a silent provider costs two deadlines and no more. -/
theorem timeouts_bounded (c : Call) (es : List Event) (s : State) :
    timeouts c s es + (if s.stalled then 1 else 0) ≤ 2 := by
  induction es generalizing s with
  | nil => simp [timeouts]; split <;> omega
  | cons e es ih =>
    have rest := ih (step c s e).1
    have stays := stall_stays c s e
    unfold timeouts
    split
    · next f p =>
      split
      · next t =>
        cases b : s.stalled
        · have := timeout_marks c s f p t
          simp [this] at rest ⊢
          omega
        · have ends := second_timeout_ends c s f p t b
          have final : (step c s (.failed f)).1.phase.terminal = true := by
            revert ends
            simp only [step, p, fail]
            split
            · simp_all
            · split <;> simp [finish, Phase.terminal]
          simp [ended_times_out_no_more c es _ final]
      · cases b : s.stalled
        · simp at rest ⊢; split at rest <;> omega
        · have := stall_stays c s (.failed f) b
          simp [this] at rest ⊢; omega
    · cases b : s.stalled
      · simp; split at rest <;> omega
      · simp [stays b] at rest ⊢; omega

/-! ## Rank: how many events a call can still accept -/

def rank (c : Call) (s : State) : Nat :=
  match s.phase with
  | .idle => 2 * limit c.toolsOff + 2 * (119 - s.offlineWaits)
  | .sending => 2 * (limit c.toolsOff - s.attempt) + 1 + 2 * (119 - s.offlineWaits)
  | .waiting => 2 * (limit c.toolsOff - s.attempt) + 2 * (119 - s.offlineWaits)
  | _ => 0

/-- R9: an event that changes the call lowers the rank. -/
theorem step_lowers_rank (c : Call) (s : State) (e : Event) (h : Good c s)
    (changed : (step c s e).1 ≠ s) : rank c (step c s e).1 < rank c s := by
  have range := limit_range c.toolsOff
  have kept := (good_step c s e h).tries.1
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  revert changed kept
  unfold step
  split <;> intro changed kept
  · next p => have := h1 p; simp_all [rank, send]; omega
  · next p => simp_all [rank, finish]; omega
  · next f p =>
    have one := h2 p
    have most := h3
    revert kept
    split
    · unfold failOffline
      split <;> simp [rank, finish, p] <;> omega
    · unfold fail
      simp only
      split <;> simp_all [rank, finish] <;> omega
  · next p => have := h4 p; simp_all [rank, send]; omega
  · next p => simp_all [rank, finish]; omega
  · next p => simp_all [rank, finish]; omega
  · next p => have := h4 p; simp_all [rank, finish]; omega
  · exact absurd rfl changed

/-- The events in `es` that change the call, from `s`: the ones it accepts. -/
def accepted (c : Call) (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (if (step c s e).1 = s then 0 else 1) + accepted c (step c s e).1 es

theorem accepted_le_rank (c : Call) (es : List Event) (s : State) (h : Good c s) :
    accepted c s es ≤ rank c s := by
  induction es generalizing s with
  | nil => simp [accepted]
  | cons e es ih =>
    have rest := ih _ (good_step c s e h)
    unfold accepted
    split
    · next same => rw [same] at rest ⊢; omega
    · next changed => have := step_lowers_rank c s e h changed; omega

/-- R9: a call accepts at most 260 events, two for each attempt and each wait for a network, and
then has ended. -/
theorem accepted_bounded (c : Call) (es : List Event) : accepted c {} es ≤ 260 := by
  have := accepted_le_rank c es {} (good_init c)
  have := limit_range c.toolsOff
  simp only [rank] at *
  omega

/-- R9: in every phase that is not an end, each answer of the world moves the call. -/
theorem answer_moves (c : Call) (s : State) :
    (s.phase = .idle → (step c s .start).1 ≠ s) ∧
      (s.phase = .sending → (step c s .succeeded).1 ≠ s ∧ ∀ f, (step c s (.failed f)).1 ≠ s) ∧
      (s.phase = .waiting → (step c s .timer).1 ≠ s) := by
  refine ⟨fun p same => ?_, fun p => ⟨fun same => ?_, fun f same => ?_⟩, fun p same => ?_⟩
  all_goals
    have := congrArg State.phase same
    revert this
    simp only [step, p]
    first
      | (simp [send, finish]; done)
      | (unfold failOffline fail; simp only; repeat' split
         all_goals simp [finish])

/-! ## No operation overflows -/

/-- Every product and sum that `retry.zig` computes without saturation fits in a `u64`, for a
reachable call with a 32-bit seed and index. -/
theorem no_overflow (c : Call) (s : State) (h : Good c s) (active : s.phase = .sending)
    (seed : c.seed < 2 ^ 32) (index : c.index < 2 ^ 32) (f : Failure) (after : Nat) :
    c.seed + c.index * 31 + s.attempt * 17 ≤ top ∧
      500 * 2 ^ (s.attempt - 1) ≤ top ∧
      min (500 * 2 ^ (s.attempt - 1)) 32000 * jitter c s.attempt ≤ top ∧
      after % 100 * jitter c s.attempt ≤ top ∧
      share s.waited (f.attempts c - s.attempt) * jitter c s.attempt ≤ top := by
  have _ := active
  have few := h.attempts
  have range := limit_range c.toolsOff
  have j := jitter_range c s.attempt
  have power : 2 ^ (s.attempt - 1) ≤ 2 ^ 10 := Nat.pow_le_pow_right (by omega) (by omega)
  have part : share s.waited (f.attempts c - s.attempt) ≤ 600000 :=
    Nat.le_trans (Nat.div_le_self _ _) (Nat.sub_le _ _)
  refine ⟨by unfold top; omega, by unfold top; omega, ?_, ?_, ?_⟩
  · have := Nat.mul_le_mul (Nat.min_le_right (500 * 2 ^ (s.attempt - 1)) 32000) j.2
    unfold top; omega
  · have := Nat.mul_le_mul (Nat.le_of_lt (Nat.mod_lt after (by omega : 100 > 0))) j.2
    unfold top; omega
  · have := Nat.mul_le_mul part j.2
    unfold top; omega

/-- R13: the same for the waits for a network, whose count fits in a `u8`. -/
theorem no_overflow_offline (c : Call) (s : State) (h : Good c s) (left : s.offlineMs < 3600000)
    (seed : c.seed < 2 ^ 32) (index : c.index < 2 ^ 32) :
    s.offlineWaits + 1 < 2 ^ 8 ∧
      c.seed + c.index * 31 + (s.offlineWaits + 1) * 17 ≤ top ∧
      500 * 2 ^ min s.offlineWaits 31 ≤ top ∧
      32000 * jitter c (s.offlineWaits + 1) ≤ top ∧
      s.offlineMs + offlineDelay c s < 2 ^ 32 := by
  have few := h.tries.2 left
  have j := jitter_range c (s.offlineWaits + 1)
  have power : 2 ^ min s.offlineWaits 31 ≤ 2 ^ 31 := Nat.pow_le_pow_right (by omega) (by omega)
  unfold top offlineDelay
  refine ⟨by omega, by omega, by omega, by omega, by omega⟩

/-! ## Which failures are transient

A provider's protocol fixes what its errors mean. `classify` maps an HTTP error to a failure, and
`streamed` maps an error event after the stream opened. The models hold a body by what the rules
read from it. -/

inductive Lane where
  | messages | responses | chat
  deriving DecidableEq, Repr

/-- The `x-should-retry` header. `other` is any value besides the exact `true` and `false`. -/
inductive ShouldRetry where
  | absent | yes | no | other
  deriving DecidableEq, Repr

/-- What an error body names: nothing the rules read, a client error that the provider's own
upstream refused, a payment that may pass later, a terminal code, or a used-up quota. -/
inductive Body where
  | plain | upstream | payment | terminal | quota
  deriving DecidableEq, Repr

structure Http where
  status : Nat
  shouldRetry : ShouldRetry := .absent
  body : Body := .plain
  /-- `retry-after-ms`, and `retry-after` in milliseconds. -/
  afterMs : Option Nat := .none
  after : Option Nat := .none
  deriving DecidableEq

def retryable (status : Nat) : Bool :=
  status == 408 || status == 409 || status == 429 || (decide (500 ≤ status) && decide (status ≤ 599))

/-- The verdict of the status and the body, without the header. -/
def Http.hopeful (l : Lane) (h : Http) : Bool :=
  match l with
  | .messages =>
    (retryable h.status || (h.status == 402 && h.body == .payment)) && h.body != .upstream
  | .responses =>
    retryable h.status && h.body != .upstream && h.body != .terminal && h.body != .quota
  | .chat =>
    (decide (500 ≤ h.status) && decide (h.status ≤ 599) && h.status != 501 && h.status != 505) ||
      (h.status == 429 && h.body != .quota)

def Http.transient (l : Lane) (h : Http) : Bool :=
  if l = .chat then h.hopeful l
  else match h.shouldRetry with
  | .yes => true
  | .no => false
  | _ => h.hopeful l

def Http.kind (l : Lane) (h : Http) : Kind :=
  if !h.transient l then .rejected
  else if h.status = 429 ∨ (l = .messages ∧ h.status = 529) then .throttled
  else if 502 ≤ h.status ∧ h.status ≤ 504 then .unavailable
  else .server

def classify (l : Lane) (h : Http) : Failure :=
  { kind := h.kind l, retryAfter := h.afterMs.or h.after }

/-- An error event's class, by the names each protocol gives it. -/
inductive Streamed where
  | overloaded | limited | broken | terminal | upstream
  deriving DecidableEq, Repr

def streamed (e : Streamed) : Failure :=
  { kind := match e with
      | .overloaded | .limited => .stream_throttled
      | .broken => .server
      | .terminal | .upstream => .rejected
    opened := true }

/-- R2: a status outside the retryable ones ends the call in every lane, unless the header asks
for another attempt or a payment may pass. -/
theorem other_statuses_end (l : Lane) (h : Http) (status : retryable h.status = false)
    (header : h.shouldRetry ≠ .yes) (body : h.status = 402 → h.body ≠ .payment) :
    (classify l h).kind = .rejected := by
  have : h.hopeful l = false := by
    cases l <;> simp [Http.hopeful, status]
    · exact fun e p => absurd p (body e)
    · simp [retryable] at status
      exact ⟨fun a b => by omega, fun e => by omega⟩
  unfold classify Http.kind Http.transient
  cases l <;> simp [this] <;> cases r : h.shouldRetry <;> simp_all

/-- R2: a used-up quota ends the call at once where the protocol names it. -/
theorem quota_ends (h : Http) (body : h.body = .quota) (status : h.status = 429)
    (header : h.shouldRetry ≠ .yes) :
    (classify .chat h).kind = .rejected ∧ (classify .responses h).kind = .rejected := by
  constructor
  · simp [classify, Http.kind, Http.transient, Http.hopeful, body, status]
  · unfold classify Http.kind Http.transient
    cases r : h.shouldRetry <;> simp_all [Http.hopeful]

/-- R11: Chat Completions defines no `x-should-retry`, so it never changes what a chat error
means. -/
theorem chat_reads_no_verdict (h : Http) (header : ShouldRetry) :
    classify .chat { h with shouldRetry := header } = classify .chat h := by
  simp [classify, Http.kind, Http.transient, Http.hopeful]

/-- R11: the lanes differ on five statuses only, for a body that names nothing and no verdict in
the header. -/
theorem lanes_agree (l m : Lane) (h : Http) (plain : h.body = .plain)
    (silent : h.shouldRetry = .absent ∨ h.shouldRetry = .other)
    (shared : h.status ≠ 408 ∧ h.status ≠ 409 ∧ h.status ≠ 501 ∧ h.status ≠ 505 ∧
      h.status ≠ 529) :
    (classify l h).kind = (classify m h).kind := by
  obtain ⟨a, b, c, d, e⟩ := shared
  have same (l : Lane) : h.transient l = retryable h.status := by
    have others : (Body.plain == .payment) = false ∧ (Body.plain != .upstream) = true ∧
        (Body.plain != .terminal) = true ∧ (Body.plain != .quota) = true := by decide
    rw [Bool.eq_iff_iff]
    rcases silent with q | q <;> cases l <;>
      simp [Http.transient, Http.hopeful, q, plain, retryable, others] <;> omega
  simp [classify, Http.kind, same, e]

/-- R4, R11: only a 429, a 529 and the statuses of an unavailable server earn the long patience. -/
theorem patience_is_for_load (c : Call) (l : Lane) (h : Http)
    (patient : (classify l h).patient c = true) :
    h.status = 429 ∨ h.status = 529 ∨ h.status = 502 ∨ h.status = 503 ∨ h.status = 504 := by
  unfold Failure.patient classify Http.kind at patient
  simp only at patient
  split at patient
  · simp at patient
  · split at patient
    · next at_ => rcases at_ with a | ⟨_, a⟩ <;> simp [a]
    · split at patient
      · omega
      · simp at patient

/-- R1, R2: an error event never earns the long patience, since the reply had begun. -/
theorem events_are_impatient (c : Call) (e : Streamed) : (streamed e).patient c = false := by
  simp [streamed, Failure.patient]

/-! ## The executable model

`lean --run Retry.lean CASES` reads one case per line: tools off, the call's index and seed, then
the events. It prints the plan and the state after each event. A line that starts with `H` or `E`
names an error, and the model prints its class. `tests/labs/retry_model_lab.zig` compares both with
the Zig core's. -/

def bit (b : Bool) : String := if b then "1" else "0"

def parseKind : String → Option Kind
  | "rejected" => some .rejected
  | "server" => some .server
  | "unavailable" => some .unavailable
  | "throttled" => some .throttled
  | "stream_throttled" => some .stream_throttled
  | "timeout" => some .timeout
  | "offline" => some .offline
  | _ => .none

/-- A failure is `kind:retry-after:opened`, with `-` for no Retry-After. -/
def parseEvent (t : String) : Option Event :=
  match t with
  | "start" => some .start
  | "ok" => some .succeeded
  | "timer" => some .timer
  | "cancel" => some .cancel
  | _ =>
    match t.splitOn ":" with
    | [kind, after, opened] =>
      (parseKind kind).map fun kind =>
        .failed { kind, retryAfter := after.toNat?, opened := opened == "1" }
    | _ => .none

/-- A constructor's name, without its namespace. -/
def name (shown : String) : String := (shown.splitOn ".").getLast!

def render (s : State) (p : Plan) : String :=
  let plan := match p with
    | .none => "none"
    | .send n => s!"send:{n}"
    | .wait w => s!"wait:{w.attempt}:{w.next}:{w.max}:{w.delay}:{bit w.asked}:{bit w.throttled}"
    | .ended phase reason => s!"end:{name (reprStr phase)}:{name (reprStr reason)}"
  let away := s!"{s.offlineWaits},{s.offlineMs}"
  s!"{name (reprStr s.phase)},{s.attempt},{s.waited},{away},{bit s.stalled}," ++
    s!"{name (reprStr s.reason)},{plan}"

def renderFailure (f : Failure) : String :=
  let after := match f.retryAfter with
    | .none => "-"
    | some ms => toString ms
  s!"{name (reprStr f.kind)}:{after}:{bit f.opened}"

/-- `H` classifies an HTTP error and `E` an error event. -/
def answerCause (tokens : List String) : String :=
  let lane := fun
    | "messages" => Lane.messages
    | "responses" => .responses
    | _ => .chat
  match tokens with
  | ["H", l, status, header, body, ms, after] =>
    let shouldRetry : ShouldRetry := match header with
      | "yes" => .yes
      | "no" => .no
      | "other" => .other
      | _ => .absent
    let body : Body := match body with
      | "upstream" => .upstream
      | "payment" => .payment
      | "terminal" => .terminal
      | "quota" => .quota
      | _ => .plain
    let h : Http :=
      { status := status.toNat!, shouldRetry, body, afterMs := ms.toNat?, after := after.toNat? }
    renderFailure (classify (lane l) h)
  | ["E", event] =>
    renderFailure (streamed (match event with
      | "overloaded" => .overloaded
      | "limited" => .limited
      | "broken" => .broken
      | "upstream" => .upstream
      | _ => .terminal))
  | _ => "bad cause"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  if tokens.head? = some "H" ∨ tokens.head? = some "E" then return answerCause tokens
  let some off := tokens[0]? | return ""
  let some index := (tokens[1]?).bind String.toNat? | return "bad index"
  let some seed := (tokens[2]?).bind String.toNat? | return "bad seed"
  let c : Call := { toolsOff := off == "1", index, seed }
  let mut s : State := {}
  let mut out := ""
  for token in tokens.drop 3 do
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step c s event
    s := next
    out := out ++ render s plan ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Retry.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
