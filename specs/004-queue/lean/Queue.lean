/-
Each accepted request ends once and no steer is lost, for every capacity and every sequence of
commands. `Queue.tla` model-checks the laws with at most 5 requests. This file proves them with
no bound, in core Lean with no library.

`step` is `step` of `src/core/queue.zig`, rule for rule, over lists in place of arrays. The
proofs balance books: a request enters when the core accepts it and leaves when it ends, and a
steer enters when the turn takes it and leaves when a call reads it or its turn drops it.
`tests/labs/queue_model_lab.zig` compares `step` here with the Zig code.
-/

inductive Turn where
  | idle | accepting | closing
  deriving DecidableEq, Repr

inductive Outcome where
  | completed | failed | cancelled
  deriving DecidableEq

structure State where
  limit : Nat
  steerLimit : Nat
  taken : Nat := 0
  turn : Turn := .idle
  running : Nat := 0
  queue : List Nat := []
  pending : List Nat := []

inductive Event where
  | send (id : Nat) (steer : Bool)
  | resend (id : Nat) (steer : Bool)
  | steer (id : Nat)
  | move (id : Nat) (before : Option Nat)
  | cancel (id : Nat)
  | start
  | next_call
  | hold
  | finish (outcome : Outcome)

inductive Plan where
  | none
  | start (id : Nat)
  | read (ids : List Nat)
  | complete | steered | dequeued | queue_full | not_queued | not_running
  deriving DecidableEq

/-- Whether the running turn takes another steer. -/
def takes (s : State) : Bool := s.turn == .accepting && decide (s.taken < s.steerLimit)

def take (s : State) (id : Nat) : State :=
  { s with pending := s.pending ++ [id], taken := s.taken + 1 }

def steer (s : State) (id : Nat) : State × Plan :=
  if ¬ id ∈ s.queue then (s, .not_queued)
  else if !takes s then (s, .not_running)
  else (take { s with queue := s.queue.erase id } id, .steered)

def readAll (s : State) : State × Plan :=
  if s.pending = [] then (s, .none) else ({ s with pending := [] }, .read s.pending)

/-- `id` right before the first `b`, or at the back. -/
def insertBefore (b id : Nat) : List Nat → List Nat
  | [] => [id]
  | x :: xs => if x = b then id :: x :: xs else x :: insertBefore b id xs

def move (s : State) (id : Nat) (before : Option Nat) : State × Plan :=
  if ¬ id ∈ s.queue then (s, .not_queued)
  else match before with
    | none => ({ s with queue := s.queue.erase id ++ [id] }, .none)
    | some b =>
      if ¬ b ∈ s.queue then (s, .not_queued)
      else if b = id then (s, .none)
      else ({ s with queue := insertBefore b id (s.queue.erase id) }, .none)

def step (s : State) (e : Event) : State × Plan :=
  match e with
  | .send id wants =>
    if wants && takes s then (take s id, .steered)
    else if s.limit ≤ s.queue.length then (s, .queue_full)
    else ({ s with queue := s.queue ++ [id] }, .none)
  | .resend id wants =>
    if !wants || !decide (id ∈ s.queue) then (s, .none)
    else if (steer s id).2 = .steered then ((steer s id).1, .steered) else ((steer s id).1, .none)
  | .steer id => steer s id
  | .move id before => move s id before
  | .cancel id =>
    if ¬ id ∈ s.queue then (s, .not_queued)
    else ({ s with queue := s.queue.erase id }, .dequeued)
  | .start =>
    if s.turn ≠ .idle then (s, .none)
    else match s.queue with
      | [] => (s, .none)
      | id :: rest =>
        ({ s with queue := rest, running := id, turn := .accepting, taken := 0 }, .start id)
  | .next_call => if s.turn ≠ .accepting then (s, .none) else readAll s
  | .hold =>
    if s.turn ≠ .accepting then (s, .none)
    else if s.pending = [] then ({ s with turn := .closing }, .complete)
    else readAll s
  | .finish _ =>
    if s.turn = .idle then (s, .none)
    else ({ s with pending := [], taken := 0, turn := .idle }, .none)

/-- The state after `es`, from `s`. -/
def run (s : State) : List Event → State
  | [] => s
  | e :: es => run (step s e).1 es

/-! ## The invariant every reachable state keeps -/

structure Good (s : State) : Prop where
  queue : s.queue.length ≤ s.limit
  pending : s.pending.length ≤ s.taken
  taken : s.taken ≤ s.steerLimit
  quiet : s.turn ≠ .accepting → s.pending = []

theorem insertBefore_length (b id : Nat) (l : List Nat) :
    (insertBefore b id l).length = l.length + 1 := by
  induction l with
  | nil => rfl
  | cons x xs ih => unfold insertBefore; split <;> simp_all

theorem erase_length (l : List Nat) (id : Nat) (h : id ∈ l) :
    (l.erase id).length + 1 = l.length := by
  have := List.length_erase_of_mem h
  have := List.length_pos_of_mem h
  omega

/-- A steer moves the request from the queue into the turn, or changes nothing. -/
theorem steer_cases (s : State) (id : Nat) :
    (id ∈ s.queue ∧ takes s = true ∧
        steer s id = (take { s with queue := s.queue.erase id } id, .steered)) ∨
      steer s id = (s, .not_queued) ∨ steer s id = (s, .not_running) := by
  by_cases mem : id ∈ s.queue <;> cases h : takes s <;> simp [steer, mem, h]

theorem good_steer (s : State) (id : Nat) (h : Good s) : Good (steer s id).1 := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  unfold steer takes take
  split
  · exact ⟨h1, h2, h3, h4⟩
  · next mem =>
    have := erase_length s.queue id (by simpa using mem)
    split
    · exact ⟨h1, h2, h3, h4⟩
    · constructor <;> simp_all <;> omega

/-- Q7 and Q9 for every capacity: the queue and the steers of a turn keep their caps, and a turn
that takes no more steers holds none unread. -/
theorem good_step (s : State) (e : Event) (h : Good s) : Good (step s e).1 := by
  have h' := h
  obtain ⟨h1, h2, h3, h4⟩ := h'
  cases e with
  | steer id => exact good_steer s id h
  | resend id wants =>
    unfold step
    simp only
    repeat' split
    all_goals first | exact h | exact good_steer s id h
  | move id before =>
    unfold step move
    simp only
    split
    · exact h
    · next mem =>
      have := erase_length s.queue id (by simpa using mem)
      repeat' split
      all_goals first | exact h | skip
      all_goals constructor <;> simp_all [insertBefore_length] <;> omega
  | cancel id =>
    unfold step
    simp only
    split
    · exact h
    · next mem =>
      have := erase_length s.queue id (by simpa using mem)
      constructor <;> simp_all <;> omega
  | _ =>
    unfold step readAll takes take
    simp only
    repeat' split
    all_goals first
      | exact h
      | (constructor <;> simp_all <;> omega)

theorem good_run (es : List Event) (s : State) (h : Good s) : Good (run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih _ (good_step s e h)

theorem limits_stay (s : State) (e : Event) :
    (step s e).1.limit = s.limit ∧ (step s e).1.steerLimit = s.steerLimit := by
  cases e <;> unfold step <;> simp only <;> (repeat' split) <;>
    simp [steer, take, readAll, move] <;> (repeat' split) <;> simp

/-! ## Each accepted request ends once -/

/-- The requests that wait or run. -/
def live (s : State) : List Nat := s.queue ++ if s.turn = .idle then [] else [s.running]

/-- The request that `e` brings into the session, when the core accepts it. -/
def accepted (s : State) (e : Event) : List Nat :=
  match e with
  | .send id _ => if (step s e).2 = .queue_full then [] else [id]
  | _ => []

/-- The request that ends in `e`: steered, withdrawn, or done with its turn. -/
def ended (s : State) (e : Event) : List Nat :=
  match e with
  | .send id _ | .resend id _ | .steer id => if (step s e).2 = .steered then [id] else []
  | .cancel id => if (step s e).2 = .dequeued then [id] else []
  | .finish _ => if s.turn = .idle then [] else [s.running]
  | _ => []

theorem count_one (id i : Nat) (l : List Nat) : (id :: l).count i = l.count i + [id].count i := by
  simp [List.count_cons]

theorem count_erase_add (l : List Nat) (id i : Nat) (h : id ∈ l) :
    (l.erase id).count i + [id].count i = l.count i := by
  rw [(List.perm_cons_erase h).count_eq i, count_one id i (l.erase id)]

theorem count_insertBefore (b id i : Nat) (l : List Nat) :
    (insertBefore b id l).count i = l.count i + [id].count i := by
  induction l with
  | nil => simp [insertBefore]
  | cons x xs ih =>
    unfold insertBefore
    split
    · exact count_one id i _
    · rw [count_one x i, count_one x i xs, ih]; omega

/-- How often `i` waits or runs. -/
theorem live_count (s : State) (i : Nat) :
    (live s).count i = s.queue.count i + if s.turn = .idle then 0 else [s.running].count i := by
  unfold live
  rw [List.count_append]
  split <;> simp

theorem steer_balances (s : State) (id i : Nat) :
    (live s).count i =
      (if (steer s id).2 = .steered then [id] else []).count i + (live (steer s id).1).count i := by
  by_cases mem : id ∈ s.queue
  · have := count_erase_add s.queue id i mem
    cases h : takes s
    · simp [steer, mem, h]
    · simp only [steer, mem, h, take, live_count, not_true_eq_false, Bool.not_true, ite_true,
        ite_false, Bool.false_eq_true]
      omega
  · simp [steer, mem]

theorem move_balances (s : State) (id i : Nat) (before : Option Nat) :
    (live (move s id before).1).count i = (live s).count i := by
  by_cases mem : id ∈ s.queue
  · have := count_erase_add s.queue id i mem
    unfold move
    rw [ite_eq_right (by simpa using mem)]
    cases before with
    | none => simp only [live_count, List.count_append]; omega
    | some b =>
      simp only
      split
      · rfl
      · split
        · rfl
        · simp only [live_count, count_insertBefore]; omega
  · simp [move, mem]

/-- The books balance at every event, for every request `i`. -/
theorem step_balances (s : State) (e : Event) (i : Nat) :
    (accepted s e).count i + (live s).count i =
      (ended s e).count i + (live (step s e).1).count i := by
  cases e with
  | send id wants =>
    by_cases h : (wants && takes s) = true
    · simp only [accepted, ended, step, h, take, live_count, ite_true, reduceCtorEq, ite_false]
    · by_cases full : s.limit ≤ s.queue.length
      · simp [accepted, ended, step, h, full]
      · simp only [accepted, ended, step, h, full, live_count, reduceCtorEq, ite_false,
          List.count_append, List.count_nil, Bool.false_eq_true]
        omega
  | move id before =>
    simp only [accepted, ended, step, move_balances]
  | steer id =>
    have := steer_balances s id i
    simp only [accepted, ended, step, List.count_nil, Nat.zero_add]
    rw [this]; congr
  | resend id wants =>
    have := steer_balances s id i
    simp only [accepted, ended, step, List.count_nil]
    split
    · simp
    · split <;> simp_all
  | cancel id =>
    by_cases mem : id ∈ s.queue
    · have := count_erase_add s.queue id i mem
      simp only [accepted, ended, step, live_count, mem, not_true_eq_false, ite_true, ite_false,
        List.count_nil]
      omega
    · simp [accepted, ended, step, mem]
  | start =>
    by_cases idle : s.turn = .idle
    · cases q : s.queue with
      | nil => simp [accepted, ended, step, idle, q]
      | cons id rest =>
        have := count_one id i rest
        simp only [accepted, ended, step, idle, q, live_count, ne_eq, not_true_eq_false,
          ite_true, ite_false, List.count_nil, reduceCtorEq]
        omega
    · simp [accepted, ended, step, idle]
  | next_call =>
    simp only [accepted, ended, step, readAll, live_count]
    repeat' split
    all_goals simp_all
  | hold =>
    simp only [accepted, ended, step, readAll, live_count]
    repeat' split
    all_goals simp_all
  | finish outcome =>
    by_cases idle : s.turn = .idle
    · simp [accepted, ended, step, idle]
    · simp only [accepted, ended, step, idle, live_count, ite_true, ite_false, List.count_nil]
      omega

/-- The requests that `f` names over a run. -/
def over (f : State → Event → List Nat) (s : State) : List Event → List Nat
  | [] => []
  | e :: es => f s e ++ over f (step s e).1 es

theorem run_balances (es : List Event) (s : State) (i : Nat) :
    (over accepted s es).count i + (live s).count i =
      (over ended s es).count i + (live (run s es)).count i := by
  induction es generalizing s with
  | nil => simp [over, run]
  | cons e es ih =>
    have := step_balances s e i
    have := ih (step s e).1
    simp only [over, run, List.count_append] at *
    omega

/-- Q1, Q3, Q4 and Q6 for a whole run: a request that the core accepted once ends at most once,
and it has ended exactly when it neither waits nor runs. -/
theorem ends_once (limit steerLimit : Nat) (es : List Event) (i : Nat)
    (once : (over accepted { limit, steerLimit } es).count i = 1) :
    (over ended { limit, steerLimit } es).count i ≤ 1 ∧
      ((over ended { limit, steerLimit } es).count i = 1 ↔
        ¬ i ∈ live (run { limit, steerLimit } es)) := by
  have h := run_balances es { limit, steerLimit } i
  simp only [live, List.count_append, List.count_nil] at h
  have mem := List.count_pos_iff (a := i) (l := live (run { limit, steerLimit } es))
  simp only [live, List.count_append] at mem
  constructor
  · simp at h; omega
  · rw [show live (run { limit, steerLimit } es) = _ from rfl, live, ← mem]
    simp at h; omega

/-- Q8: once every turn ended and the queue is empty, every accepted request ended. -/
theorem all_end (limit steerLimit : Nat) (es : List Event) (i : Nat)
    (idle : (run { limit, steerLimit } es).turn = .idle)
    (empty : (run { limit, steerLimit } es).queue = []) :
    (over ended { limit, steerLimit } es).count i =
      (over accepted { limit, steerLimit } es).count i := by
  have h := run_balances es { limit, steerLimit } i
  simp [live, idle, empty] at h
  omega

/-! ## No steer is lost -/

/-- The steer that the turn takes in `e`. -/
def taken (s : State) (e : Event) : List Nat :=
  match e with
  | .send id _ | .resend id _ | .steer id => if (step s e).2 = .steered then [id] else []
  | _ => []

/-- The steers that the next model call reads in `e`. -/
def reads (s : State) (e : Event) : List Nat :=
  match (step s e).2 with
  | .read ids => ids
  | _ => []

/-- The steers that end unread with their turn. -/
def dropped (s : State) (e : Event) : List Nat :=
  match e with
  | .finish _ => s.pending
  | _ => []

/-- Q4 and Q5: the turn's steers are read in the order it took them, once each, or they wait, or
their turn ends. `start` finds none unread. -/
theorem steers_balance (s : State) (e : Event) (h : Good s) :
    s.pending ++ taken s e = reads s e ++ dropped s e ++ (step s e).1.pending := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  cases e with
  | send id wants =>
    simp only [taken, reads, dropped, step, take]
    repeat' split
    all_goals simp_all
  | steer id =>
    rcases steer_cases s id with ⟨_, _, h⟩ | h | h <;> simp [taken, reads, dropped, step, h, take]
  | resend id wants =>
    by_cases asks : (!wants || !decide (id ∈ s.queue)) = true
    · simp only [taken, reads, dropped, step, asks]; simp
    · rcases steer_cases s id with ⟨_, _, h⟩ | h | h <;>
        simp [taken, reads, dropped, step, asks, h, take]
  | move id before =>
    simp only [taken, reads, dropped, step, move]
    repeat' split
    all_goals simp_all
  | cancel id =>
    by_cases mem : id ∈ s.queue <;> simp [taken, reads, dropped, step, mem]
  | start =>
    by_cases idle : s.turn = .idle
    · cases q : s.queue <;> simp [taken, reads, dropped, step, idle, q]
    · simp [taken, reads, dropped, step, idle]
  | next_call =>
    simp only [taken, reads, dropped, step, readAll]
    repeat' split
    all_goals simp_all
  | hold =>
    simp only [taken, reads, dropped, step, readAll]
    repeat' split
    all_goals simp_all
  | finish outcome =>
    by_cases idle : s.turn = .idle
    · simp [taken, reads, dropped, step, idle, h4 (by simp [idle])]
    · simp [taken, reads, dropped, step, idle]

/-- Q5: a turn that a hold closed drops nothing when it ends. -/
theorem closed_drops_none (s : State) (h : Good s) (outcome : Outcome)
    (closed : s.turn = .closing) : dropped s (.finish outcome) = [] := by
  simp [dropped, h.quiet (by simp [closed])]

/-- Q5: a hold closes the turn only when no steer waits. Otherwise it reads them all. -/
theorem hold_reads_or_closes (s : State) (running : s.turn = .accepting) :
    ((step s .hold).2 = .complete ∧ s.pending = []) ∨
      ((step s .hold).2 = .read s.pending ∧ (step s .hold).1.turn = .accepting) := by
  by_cases h : s.pending = [] <;> simp [step, readAll, running, h]

/-! ## Requests start in the host's order -/

/-- The request that `e` starts. -/
def started (s : State) (e : Event) : List Nat :=
  match (step s e).2 with
  | .start id => [id]
  | _ => []

/-- The request that `e` puts in the queue. -/
def queued (s : State) (e : Event) : List Nat :=
  match e with
  | .send id _ => if (step s e).2 = .none then [id] else []
  | _ => []

def Event.moves : Event → Bool
  | .move _ _ => true
  | _ => false

theorem order_step (s : State) (e : Event) (still : e.moves = false) :
    (started s e ++ (step s e).1.queue).Sublist (s.queue ++ queued s e) := by
  cases e with
  | send id wants =>
    simp only [started, queued, step, take]
    repeat' split
    all_goals simp_all
  | steer id =>
    rcases steer_cases s id with ⟨_, _, h⟩ | h | h <;>
      simp [started, queued, step, h, take, List.erase_sublist]
  | resend id wants =>
    by_cases asks : (!wants || !decide (id ∈ s.queue)) = true
    · simp only [started, queued, step, asks]; simp
    · rcases steer_cases s id with ⟨_, _, h⟩ | h | h <;>
        simp [started, queued, step, asks, h, take, List.erase_sublist]
  | move id before => simp [Event.moves] at still
  | cancel id =>
    by_cases mem : id ∈ s.queue <;> simp [started, queued, step, mem, List.erase_sublist]
  | start =>
    by_cases idle : s.turn = .idle
    · cases q : s.queue <;> simp [started, queued, step, idle, q]
    · simp [started, queued, step, idle]
  | next_call =>
    simp only [started, queued, step, readAll]
    repeat' split
    all_goals simp_all
  | hold =>
    simp only [started, queued, step, readAll]
    repeat' split
    all_goals simp_all
  | finish outcome =>
    by_cases idle : s.turn = .idle <;> simp [started, queued, step, idle]

/-- Q2: without a move, requests start in the order they were queued, whatever is steered or
withdrawn between them. -/
theorem fifo (es : List Event) (s : State) (still : ∀ e ∈ es, e.moves = false) :
    (over started s es ++ (run s es).queue).Sublist (s.queue ++ over queued s es) := by
  induction es generalizing s with
  | nil => simp [over, run]
  | cons e es ih =>
    have one := order_step s e (still e List.mem_cons_self)
    have rest := ih (step s e).1 (fun e' m => still e' (List.mem_cons_of_mem _ m))
    simp only [over, run, List.append_assoc]
    refine (List.Sublist.append_left rest _).trans ?_
    rw [← List.append_assoc, ← List.append_assoc]
    exact List.Sublist.append_right one _

/-- Q2: a move keeps the order of every other request. -/
theorem move_keeps_others (s : State) (id : Nat) (before : Option Nat) (once : s.queue.Nodup) :
    (step s (.move id before)).1.queue.filter (· ≠ id) = s.queue.filter (· ≠ id) := by
  have gone : (s.queue.erase id).filter (· ≠ id) = s.queue.filter (· ≠ id) := by
    rw [once.erase_eq_filter, List.filter_filter]
    congr 1
    funext x
    by_cases x = id <;> simp_all
  have insert (b : Nat) (l : List Nat) :
      (insertBefore b id l).filter (· ≠ id) = l.filter (· ≠ id) := by
    induction l with
    | nil => simp [insertBefore]
    | cons x xs ih =>
      unfold insertBefore
      split
      · simp
      · rw [List.filter_cons, List.filter_cons, ih]
  unfold step move
  simp only
  repeat' split
  all_goals first
    | rfl
    | (rw [insert]; exact gone)
    | (simp only [List.filter_append, gone]; simp)

/-! ## The bound on a wait -/

/-- Without a move, a request with `k` ahead of it leaves the queue within `k + 1` starts. -/
theorem waits_bounded (es : List Event) (s : State) (i k : Nat) (before after : List Nat)
    (place : s.queue = before ++ i :: after) (len : before.length = k)
    (still : ∀ e ∈ es, e.moves = false) (fresh : ¬ i ∈ over queued s es) (one : ¬ i ∈ after)
    (first : ¬ i ∈ before) (waits : i ∈ (run s es).queue) :
    (over started s es).length ≤ k := by
  have order := fifo es s still
  obtain ⟨front, back, split⟩ := List.append_of_mem waits
  rw [split, place] at order
  -- `i` occurs once on the right, so what stands before it on the left comes from `before`.
  have key : ∀ (p q b r : List Nat), (p ++ i :: q).Sublist (b ++ i :: r) → ¬ i ∈ b → ¬ i ∈ r →
      p.length ≤ b.length := by
    intro p q b
    induction b generalizing p with
    | nil =>
      intro r sub _ out
      cases p with
      | nil => simp
      | cons x xs =>
        exfalso
        simp only [List.nil_append, List.cons_append] at sub
        have tail : (xs ++ i :: q).Sublist r := by
          cases sub with
          | cons _ h => exact (List.sublist_cons_self _ _).trans h
          | cons_cons _ h => exact h
        exact out (tail.subset (by simp))
    | cons y ys ih =>
      intro r sub notin out
      cases p with
      | nil => simp
      | cons x xs =>
        simp only [List.cons_append] at sub
        have tail : (xs ++ i :: q).Sublist (ys ++ i :: r) := by
          cases sub with
          | cons _ h => exact (List.sublist_cons_self _ _).trans h
          | cons_cons _ h => exact h
        have := ih xs r tail (fun m => notin (List.mem_cons_of_mem _ m)) out
        simp; omega
  have shaped : ((over started s es ++ front) ++ i :: back).Sublist
      (before ++ i :: (after ++ over queued s es)) := by simpa using order
  have := key _ _ _ _ shaped first (by simp [one, fresh])
  simp at this
  omega

/-! ## Repeated commands -/

/-- Q3: a resend without steer changes nothing. -/
theorem resend_quiet (s : State) (id : Nat) : step s (.resend id false) = (s, .none) := by
  simp [step]

/-- A refused command changes nothing. -/
theorem refusal_changes_nothing (s : State) (e : Event)
    (no : (step s e).2 = .queue_full ∨ (step s e).2 = .not_queued ∨ (step s e).2 = .not_running) :
    (step s e).1 = s := by
  revert no
  cases e with
  | resend id wants =>
    by_cases asks : (!wants || !decide (id ∈ s.queue)) = true
    · simp only [step, asks]; simp
    · rcases steer_cases s id with ⟨_, _, h⟩ | h | h <;> simp [step, asks, h]
  | _ =>
    simp only [step, steer, take, move, readAll]
    repeat' split
    all_goals simp_all

/-! ## The executable model

`lean --run Queue.lean CASES` reads one case per line: the two limits, then the events. It prints
the plan and the state after each event, and `tests/labs/queue_model_lab.zig` compares them with
the Zig core's. -/

def parseEvent (t : String) : Option Event := do
  let rest := (t.drop 1).toString
  match (t.take 1).toString with
  | "s" => return .send (← rest.toNat?) false
  | "S" => return .send (← rest.toNat?) true
  | "r" => return .resend (← rest.toNat?) false
  | "R" => return .resend (← rest.toNat?) true
  | "t" => return .steer (← rest.toNat?)
  | "c" => return .cancel (← rest.toNat?)
  | "m" => match rest.splitOn "," with
    | [id, "-"] => return .move (← id.toNat?) none
    | [id, before] => return .move (← id.toNat?) (some (← before.toNat?))
    | _ => none
  | "g" => return .start
  | "n" => return .next_call
  | "h" => return .hold
  | "e" => match rest with
    | "0" => return .finish .completed
    | "1" => return .finish .failed
    | "2" => return .finish .cancelled
    | _ => none
  | _ => none

def ids (l : List Nat) : String := String.intercalate "," (l.map toString)

def render (s : State) (p : Plan) : String :=
  let plan := match p with
    | .none => "none"
    | .start id => s!"start:{id}"
    | .read l => s!"read:{ids l}"
    | .complete => "complete"
    | .steered => "steered"
    | .dequeued => "dequeued"
    | .queue_full => "queue_full"
    | .not_queued => "not_queued"
    | .not_running => "not_running"
  let turn := (reprStr s.turn).splitOn "." |>.getLast!
  let running := if s.turn = .idle then 0 else s.running
  s!"{plan}|{turn}|{running}|{s.taken}|{ids s.queue}|{ids s.pending}"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some limit := (tokens[0]?).bind String.toNat? | return "bad limits"
  let some steerLimit := (tokens[1]?).bind String.toNat? | return "bad limits"
  let mut s : State := { limit, steerLimit }
  let mut out := ""
  for token in tokens.drop 2 do
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step s event
    s := next
    out := out ++ render s plan ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Queue.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
