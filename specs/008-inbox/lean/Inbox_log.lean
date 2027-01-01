/-
The rows of an inbox in a store, for every log, every number of writers and every clock.
`bindings/zig/sim/inbox_log.zig` samples such logs, and `Inbox.tla` has no rows.

`ingest` is `Log.ingest` of `src/inbox/log.blood`, and `tests/labs/inbox_log_model_lab.zig` compares
the two. `Written` holds the logs that the protocol can write. The store accepts an append only at
the length that its writer read, so each writer decided on the whole log before its row, whatever
its clock said. A writer's clock decides only when it writes a lease row or a withdraw, and
`Written` allows both at any time.
-/

inductive Status where
  | queued | claimed | withdrawn | answered | lost
  deriving DecidableEq

inductive Row where
  | lease (owner until_ : Nat) (waiting : List Nat)
  | msg
  | claim (seq : Nat)
  | withdraw (seq : Nat)
  | answer (seq : Nat)
  | unread

structure Message where
  seq : Nat
  status : Status := .queued

structure Log where
  me : Nat
  /-- The message that this process sent. -/
  mine : Option Nat := none
  length : Nat := 0
  lease : Option (Nat × Nat) := none
  messages : List Message := []
  /-- The process acted as the owner, and no other process wrote a lease row since. -/
  owning : Bool := false
  taken : Bool := false
  based : Bool := true

def settle (seq : Nat) (was now : Status) (m : Message) : Message :=
  if m.seq = seq ∧ m.status = was then { m with status := now } else m

/-- Joins the messages that the base row names, which lie before it, in ascending order. -/
def join (position : Nat) (messages : List Message) (seq : Nat) : List Message :=
  if seq ≤ position ∧ messages.all (·.seq < seq) then messages ++ [{ seq }] else messages

/-- A lease row of another process than the last holder ends the claim of this process's message. -/
def strand (l : Log) (owner : Nat) (messages : List Message) : List Message :=
  match l.lease, l.mine with
  | some (holder, _), some n =>
    if holder ≠ owner then messages.map (settle n .claimed .lost) else messages
  | _, _ => messages

def ingest (l : Log) (row : Row) : Log :=
  let position := l.length
  let l := { l with length := position + 1 }
  match row with
  | .lease owner until_ waiting =>
    { l with
      messages := strand l owner
        (if l.based then l.messages else waiting.foldl (join position) l.messages)
      based := true
      taken := l.taken || (l.owning && owner ≠ l.me)
      owning := l.owning && owner = l.me
      lease := some (owner, until_) }
  | .msg => { l with messages := l.messages ++ [{ seq := position + 1 }] }
  | .claim seq => { l with messages := l.messages.map (settle seq .queued .claimed) }
  | .withdraw seq => { l with messages := l.messages.map (settle seq .queued .withdrawn) }
  | .answer seq => { l with messages := l.messages.map (settle seq .claimed .answered) }
  | .unread => l

def view (l : Log) (rows : List Row) : Log := rows.foldl ingest l

/-- `Log.owned`: the last lease row is this process's and stands. The rows decide, not a clock. -/
def owned (l : Log) : Log × Bool :=
  match l.lease with
  | some (owner, until_) =>
    if l.taken || until_ = 0 || owner ≠ l.me then (l, false) else ({ l with owning := true }, true)
  | none => (l, false)

def queued (l : Log) : List Nat := (l.messages.filter (·.status = .queued)).map (·.seq)

def statusOf (l : Log) (seq : Nat) : Option Status :=
  (l.messages.find? (·.seq = seq)).map (·.status)

/-! ## X2: the first claim or withdraw of a message decides it, for good -/

theorem find_settle (messages : List Message) (seq n : Nat) (was now : Status) :
    ((messages.map (settle seq was now)).find? (·.seq = n)).map (·.status) =
      ((messages.find? (·.seq = n)).map (·.status)).map
        (fun s => if n = seq ∧ s = was then now else s) := by
  induction messages with
  | nil => simp
  | cons m ms ih =>
    have same : (settle seq was now m).seq = m.seq := by unfold settle; split <;> rfl
    simp only [List.map_cons, List.find?_cons, same]
    by_cases h : m.seq = n
    · simp only [h, decide_true, Option.map_some]
      unfold settle
      subst h
      split <;> simp_all
    · simp only [h, decide_false]
      exact ih

theorem find_append (messages more : List Message) (n : Nat) (s : Status)
    (h : (messages.find? (·.seq = n)).map (·.status) = some s) :
    ((messages ++ more).find? (·.seq = n)).map (·.status) = some s := by
  rw [List.find?_append]
  cases found : messages.find? (·.seq = n) <;> simp_all

theorem find_join (position : Nat) (waiting : List Nat) (messages : List Message) (n : Nat)
    (s : Status) (h : (messages.find? (·.seq = n)).map (·.status) = some s) :
    ((waiting.foldl (join position) messages).find? (·.seq = n)).map (·.status) = some s := by
  induction waiting generalizing messages with
  | nil => exact h
  | cons w ws ih =>
    apply ih
    unfold join
    split
    · exact find_append _ _ _ _ h
    · exact h

/-- How a message moves from one row to the next. -/
def Follows : Status → Status → Prop
  | .queued, _ => True
  | .claimed, s => s = .claimed ∨ s = .answered ∨ s = .lost
  | .withdrawn, s => s = .withdrawn
  | .answered, s => s = .answered
  | .lost, s => s = .lost

theorem follows_strand (l : Log) (owner : Nat) (messages : List Message) (n : Nat) (s : Status)
    (h : (messages.find? (·.seq = n)).map (·.status) = some s) :
    ∃ t, ((strand l owner messages).find? (·.seq = n)).map (·.status) = some t ∧ Follows s t := by
  have refl : Follows s s := by cases s <;> simp [Follows]
  unfold strand
  split
  · split
    · rw [find_settle, h, Option.map_some]
      refine ⟨_, rfl, ?_⟩
      split <;> cases s <;> simp_all [Follows]
    · exact ⟨s, h, refl⟩
  · exact ⟨s, h, refl⟩

theorem follows_step (l : Log) (row : Row) (n : Nat) (s : Status) (h : statusOf l n = some s) :
    ∃ t, statusOf (ingest l row) n = some t ∧ Follows s t := by
  have refl : Follows s s := by cases s <;> simp [Follows]
  unfold statusOf at *
  cases row with
  | lease owner until_ waiting =>
    simp only [ingest]
    apply follows_strand
    split
    · exact h
    · exact find_join _ _ _ _ _ h
  | msg => exact ⟨s, find_append _ _ _ _ h, refl⟩
  | unread => exact ⟨s, h, refl⟩
  | claim seq =>
    simp only [ingest, find_settle, h, Option.map_some]
    refine ⟨_, rfl, ?_⟩
    split <;> cases s <;> simp_all [Follows]
  | withdraw seq =>
    simp only [ingest, find_settle, h, Option.map_some]
    refine ⟨_, rfl, ?_⟩
    split <;> cases s <;> simp_all [Follows]
  | answer seq =>
    simp only [ingest, find_settle, h, Option.map_some]
    refine ⟨_, rfl, ?_⟩
    split <;> cases s <;> simp_all [Follows]

theorem follows_trans (a b c : Status) (h : Follows a b) (k : Follows b c) : Follows a c := by
  cases a <;> cases b <;> simp_all [Follows]

/-- X2 for every log: a claimed message is never withdrawn, a withdrawn one is never claimed, and
one answer stands, whatever rows follow. -/
theorem decided_once (rows : List Row) (l : Log) (n : Nat) (s : Status)
    (h : statusOf l n = some s) : ∃ t, statusOf (view l rows) n = some t ∧ Follows s t := by
  induction rows generalizing l s with
  | nil => exact ⟨s, h, by cases s <;> simp [Follows]⟩
  | cons row rows ih =>
    obtain ⟨t, now, one⟩ := follows_step l row n s h
    obtain ⟨u, last, rest⟩ := ih _ t now
    exact ⟨u, last, follows_trans _ _ _ one rest⟩

/-! ## The messages that wait -/

theorem queued_append (messages : List Message) (n : Nat) :
    ((messages ++ [({ seq := n } : Message)]).filter (·.status = .queued)).map (·.seq) =
      (messages.filter (·.status = .queued)).map (·.seq) ++ [n] := by
  simp [List.filter_append]

theorem queued_settle (messages : List Message) (n : Nat) (now : Status) (h : now ≠ .queued) :
    ((messages.map (settle n .queued now)).filter (·.status = .queued)).map (·.seq) =
      ((messages.filter (·.status = .queued)).map (·.seq)).filter (· ≠ n) := by
  induction messages with
  | nil => rfl
  | cons m ms ih =>
    simp only [List.map_cons, List.filter_cons]
    unfold settle at *
    by_cases q : m.status = .queued <;> by_cases e : m.seq = n <;> simp_all

theorem queued_claimed (messages : List Message) (n : Nat) (now : Status) (h : now ≠ .queued) :
    ((messages.map (settle n .claimed now)).filter (·.status = .queued)).map (·.seq) =
      (messages.filter (·.status = .queued)).map (·.seq) := by
  induction messages with
  | nil => rfl
  | cons m ms ih =>
    simp only [List.map_cons, List.filter_cons]
    unfold settle at *
    by_cases q : m.status = .claimed <;> by_cases e : m.seq = n <;> simp_all <;>
      cases hs : m.status <;> simp_all

theorem queued_strand (l : Log) (owner : Nat) (messages : List Message) :
    ((strand l owner messages).filter (·.status = .queued)).map (·.seq) =
      (messages.filter (·.status = .queued)).map (·.seq) := by
  unfold strand
  split
  · split
    · exact queued_claimed _ _ _ (by decide)
    · rfl
  · rfl

/-- What one row does to the waiting messages of a log read from its first row. -/
def waits (position : Nat) (waiting : List Nat) : Row → List Nat
  | .msg => waiting ++ [position + 1]
  | .claim n | .withdraw n => waiting.filter (· ≠ n)
  | _ => waiting

theorem queued_ingest (l : Log) (row : Row) (h : l.based = true) :
    queued (ingest l row) = waits l.length (queued l) row ∧ (ingest l row).based = true ∧
      (ingest l row).length = l.length + 1 := by
  cases row <;> simp only [ingest, waits, queued, h, and_true, ite_true]
  · exact queued_strand _ _ _
  · exact queued_append _ _
  · exact queued_settle _ _ _ (by decide)
  · exact queued_settle _ _ _ (by decide)
  · exact queued_claimed _ _ _ (by decide)

/-- Two readers of the same rows see the same messages wait, whoever they are. -/
theorem same_queue (rows : List Row) (a b : Log) (ha : a.based = true) (hb : b.based = true)
    (length : a.length = b.length) (same : queued a = queued b) :
    queued (view a rows) = queued (view b rows) := by
  induction rows generalizing a b with
  | nil => exact same
  | cons row rows ih =>
    obtain ⟨qa, ba, la⟩ := queued_ingest a row ha
    obtain ⟨qb, bb, lb⟩ := queued_ingest b row hb
    exact ih _ _ ba bb (by omega) (by rw [qa, qb, same, length])

/-! ## The logs that the protocol writes -/

def fresh (me : Nat) : Log := { me }

/-- The messages that wait after `rows`. Every reader agrees on them (`same_queue`). -/
def waitingAfter (rows : List Row) : List Nat := queued (view (fresh 0) rows)

def lastLease (rows : List Row) : Option (Nat × Nat) := (view (fresh 0) rows).lease

/-- Whether process `p`, having read all of `rows`, may append `row`. A sender keeps to the limit
(X7). The holder of the last lease row claims the oldest message (X3), and releases with none
waiting (X4). Any process may take the lease or withdraw a waiting message, since `Written` trusts
no clock. A lease row names the messages that wait. -/
def Allowed (limit : Nat) (rows : List Row) (p : Nat) : Row → Prop
  | .msg => (waitingAfter rows).length < limit
  | .claim n => (∃ until_, lastLease rows = some (p, until_) ∧ until_ ≠ 0) ∧
      (waitingAfter rows).head? = some n
  | .withdraw n => n ∈ waitingAfter rows
  | .answer _ => ∃ until_, lastLease rows = some (p, until_) ∧ until_ ≠ 0
  | .lease owner until_ waiting => owner = p ∧ waiting = waitingAfter rows ∧
      (until_ = 0 → waitingAfter rows = [])
  | .unread => True

inductive Written (limit : Nat) : List Row → Prop
  | empty : Written limit []
  | append (rows : List Row) (p : Nat) (row : Row) : Written limit rows →
      Allowed limit rows p row → Written limit (rows ++ [row])

theorem view_snoc (l : Log) (rows : List Row) (row : Row) :
    view l (rows ++ [row]) = ingest (view l rows) row := by
  simp [view]

theorem read_based (rows : List Row) (l : Log) (h : l.based = true) :
    (view l rows).based = true ∧ (view l rows).length = l.length + rows.length := by
  induction rows generalizing l with
  | nil => exact ⟨h, rfl⟩
  | cons row rows ih =>
    obtain ⟨_, based, length⟩ := queued_ingest l row h
    obtain ⟨b, n⟩ := ih _ based
    exact ⟨b, by simp only [view, List.foldl_cons, List.length_cons] at *; omega⟩

theorem waiting_snoc (rows : List Row) (row : Row) :
    waitingAfter (rows ++ [row]) = waits rows.length (waitingAfter rows) row := by
  have base := read_based rows (fresh 0) rfl
  unfold waitingAfter
  rw [view_snoc, (queued_ingest _ row base.1).1, base.2]
  simp [fresh]

/-- X7: at most `limit` messages wait in any log that the protocol writes. -/
theorem waiting_bounded (limit : Nat) (rows : List Row) (h : Written limit rows) :
    (waitingAfter rows).length ≤ limit := by
  induction h with
  | empty => simp [waitingAfter, view, queued, fresh]
  | append rows p row _ allowed ih =>
    rw [waiting_snoc]
    cases row <;> simp only [waits, Allowed] at * <;>
      first
        | exact ih
        | (simp only [List.length_append, List.length_singleton]; omega)
        | exact Nat.le_trans (List.length_filter_le _ _) ih

/-- The seqs of the claim rows, in the order of the log. -/
def claims : List Row → List Nat
  | [] => []
  | .claim n :: rows => n :: claims rows
  | _ :: rows => claims rows

theorem claims_append (a b : List Row) : claims (a ++ b) = claims a ++ claims b := by
  induction a with
  | nil => rfl
  | cons row rows ih => cases row <;> simp [claims, ih]

/-- What every written log keeps: the waiting messages ascend, and each one is younger than every
claimed one. -/
structure InOrder (rows : List Row) : Prop where
  ascends : (waitingAfter rows).Pairwise (· < ·)
  within : ∀ n ∈ waitingAfter rows, n ≤ rows.length
  claimed : ∀ c ∈ claims rows, c ≤ rows.length ∧ ∀ n ∈ waitingAfter rows, c < n
  claims : (claims rows).Pairwise (· < ·)

theorem inOrder_keep (rows : List Row) (row : Row) (h : InOrder rows) (keep : Nat → Bool)
    (waiting : waitingAfter (rows ++ [row]) = (waitingAfter rows).filter keep)
    (none : claims [row] = []) : InOrder (rows ++ [row]) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  have sub : ∀ n ∈ waitingAfter (rows ++ [row]), n ∈ waitingAfter rows := by
    intro n m; rw [waiting] at m; exact (List.mem_filter.mp m).1
  constructor
  · rw [waiting]; exact h1.filter _
  · intro n m; have := h2 n (sub n m); simp; omega
  · intro c m
    rw [claims_append, none, List.append_nil] at m
    exact ⟨by have := (h3 c m).1; simp; omega, fun n k => (h3 c m).2 n (sub n k)⟩
  · rw [claims_append, none, List.append_nil]; exact h4

theorem written_inOrder (limit : Nat) (rows : List Row) (h : Written limit rows) :
    InOrder rows := by
  induction h with
  | empty => constructor <;> simp [waitingAfter, view, queued, fresh, claims]
  | append rows p row _ allowed ih =>
    have next := waiting_snoc rows row
    have all : (waitingAfter rows).filter (fun _ => true) = waitingAfter rows := by simp
    cases row with
    | lease owner until_ waiting => exact inOrder_keep rows _ ih _ (next.trans all.symm) rfl
    | answer n => exact inOrder_keep rows _ ih _ (next.trans all.symm) rfl
    | unread => exact inOrder_keep rows _ ih _ (next.trans all.symm) rfl
    | withdraw n => exact inOrder_keep rows _ ih _ next rfl
    | msg =>
      obtain ⟨h1, h2, h3, h4⟩ := ih
      simp only [waits] at next
      constructor
      · rw [next, List.pairwise_append]
        exact ⟨h1, by simp, fun a m b k => by
          have := h2 a m; simp at k; omega⟩
      · intro n m
        rw [next] at m
        rcases List.mem_append.mp m with m | m
        · have := h2 n m; simp; omega
        · simp at m; simp; omega
      · intro c m
        rw [claims_append] at m
        simp only [claims, List.append_nil] at m
        refine ⟨by have := (h3 c m).1; simp; omega, ?_⟩
        intro n k
        rw [next] at k
        rcases List.mem_append.mp k with k | k
        · exact (h3 c m).2 n k
        · have := (h3 c m).1; simp at k; omega
      · rw [claims_append]; simpa [claims] using h4
    | claim n =>
      obtain ⟨h1, h2, h3, h4⟩ := ih
      simp only [waits] at next
      obtain ⟨_, head⟩ := allowed
      have mem : n ∈ waitingAfter rows := List.mem_of_mem_head? (by simp [head])
      have least : ∀ k ∈ waitingAfter rows, k ≠ n → n < k := by
        cases w : waitingAfter rows with
        | nil => simp [w] at head
        | cons first rest =>
          rw [w] at head h1
          simp only [List.head?_cons, Option.some.injEq] at head
          subst head
          intro k m ne
          rcases List.mem_cons.mp m with e | m
          · exact absurd e ne
          · exact (List.pairwise_cons.mp h1).1 k m
      constructor
      · rw [next]; exact h1.filter _
      · intro k m; rw [next] at m
        have := h2 k ((List.mem_filter.mp m).1); simp; omega
      · intro c m
        rw [claims_append] at m
        have bound : c ≤ rows.length ∧ (c = n ∨ c < n) := by
          rcases List.mem_append.mp m with m | m
          · exact ⟨(h3 c m).1, Or.inr ((h3 c m).2 n mem)⟩
          · simp [claims] at m; subst m; exact ⟨h2 _ mem, Or.inl rfl⟩
        refine ⟨by simp; omega, ?_⟩
        intro k j
        rw [next] at j
        have := least k ((List.mem_filter.mp j).1) (by simpa using (List.mem_filter.mp j).2)
        omega
      · rw [claims_append, List.pairwise_append]
        refine ⟨h4, by simp [claims], ?_⟩
        intro c m k j
        simp [claims] at j
        subst j
        exact (h3 c m).2 _ mem

/-- X2 and X3 for every log that the protocol writes: the claims ascend, so owners take messages
in the order senders queued them, and no message is claimed twice. -/
theorem claims_ascend (limit : Nat) (rows : List Row) (h : Written limit rows) :
    (claims rows).Pairwise (· < ·) := (written_inOrder limit rows h).claims

/-! ## X1: the rows decide who owns the session -/

theorem lease_same (rows : List Row) (a b : Log) (h : a.lease = b.lease) :
    (view a rows).lease = (view b rows).lease := by
  induction rows generalizing a b with
  | nil => exact h
  | cons row rows ih => exact ih _ _ (by cases row <;> simp [ingest, h])

/-- A process that believes it owns the session after it read `rows` wrote the last lease row, and
that row is no release. The belief needs no clock. -/
theorem owner_is_last (rows : List Row) (p : Nat) (h : (owned (view (fresh p) rows)).2 = true) :
    ∃ until_, lastLease rows = some (p, until_) ∧ until_ ≠ 0 := by
  have me : ∀ (rows : List Row) (l : Log), (view l rows).me = l.me := by
    intro rows
    induction rows with
    | nil => intro l; rfl
    | cons row rows ih => intro l; exact (ih _).trans (by cases row <;> rfl)
  have same := lease_same rows (fresh p) (fresh 0) rfl
  unfold owned at h
  split at h
  · next owner until_ found =>
    split at h
    · simp at h
    · next no =>
      rw [me] at no
      simp [fresh] at no
      have mine : owner = p := Decidable.byContradiction (fun ne => by simp [ne] at no)
      exact ⟨until_, by unfold lastLease; rw [← same, found, mine], no.1.2⟩
  · simp at h

/-- So two processes that read the whole log never both believe it. A store that refuses an append
at an old length therefore takes claims and answers from one process at a time. -/
theorem one_owner (rows : List Row) (p q : Nat) (hp : (owned (view (fresh p) rows)).2 = true)
    (hq : (owned (view (fresh q) rows)).2 = true) : p = q := by
  obtain ⟨_, a, _⟩ := owner_is_last rows p hp
  obtain ⟨_, b, _⟩ := owner_is_last rows q hq
  simp_all

/-! ## X5: no answer follows a lost message -/

/-- Whether process `p` may answer message `n`. It claimed the message while it held the lease, and
it read no lease row of another process since, which would have ended its hold (`Log.taken`). -/
def Answerable (rows : List Row) (p n : Nat) : Prop :=
  ∃ before after, rows = before ++ .claim n :: after ∧ n ∈ waitingAfter before ∧
    (∃ until_, lastLease before = some (p, until_)) ∧
    ∀ owner until_ waiting, .lease owner until_ waiting ∈ after → owner = p

/-- The seqs of a log read from its first row ascend, so each names one message. -/
def Ascends (l : Log) : Prop :=
  l.based = true ∧ (l.messages.map (·.seq)).Pairwise (· < ·) ∧
    ∀ n ∈ l.messages.map (·.seq), n ≤ l.length

theorem settle_seqs (messages : List Message) (n : Nat) (was now : Status) :
    (messages.map (settle n was now)).map (·.seq) = messages.map (·.seq) := by
  rw [List.map_map]
  apply List.map_congr_left
  intro m _
  simp only [Function.comp, settle]
  split <;> rfl

theorem strand_seqs (l : Log) (owner : Nat) (messages : List Message) :
    (strand l owner messages).map (·.seq) = messages.map (·.seq) := by
  unfold strand
  split
  · split
    · exact settle_seqs _ _ _ _
    · rfl
  · rfl

theorem ascends_step (l : Log) (row : Row) (h : Ascends l) : Ascends (ingest l row) := by
  obtain ⟨based, order, within⟩ := h
  have wide : ∀ n ∈ l.messages.map (·.seq), n ≤ l.length + 1 :=
    fun n m => Nat.le_succ_of_le (within n m)
  cases row with
  | lease owner until_ waiting =>
    simp only [Ascends, ingest, based, ite_true, strand_seqs]
    exact ⟨trivial, order, wide⟩
  | msg =>
    simp only [Ascends, ingest, based, List.map_append, List.map_cons, List.map_nil]
    refine ⟨trivial, ?_, ?_⟩
    · rw [List.pairwise_append]
      exact ⟨order, by simp, fun a m b k => by have := within a m; simp at k; omega⟩
    · intro n m
      rcases List.mem_append.mp m with m | m
      · exact wide n m
      · simp at m; omega
  | unread => exact ⟨based, order, wide⟩
  | claim n | withdraw n | answer n =>
    simp only [Ascends, ingest, settle_seqs]
    exact ⟨based, order, wide⟩

theorem ascends_view (rows : List Row) (l : Log) (h : Ascends l) : Ascends (view l rows) := by
  induction rows generalizing l with
  | nil => exact h
  | cons row rows ih => exact ih _ (ascends_step l row h)

theorem find_queued (messages : List Message) (n : Nat)
    (order : (messages.map (·.seq)).Pairwise (· < ·))
    (h : n ∈ (messages.filter (·.status = .queued)).map (·.seq)) :
    (messages.find? (·.seq = n)).map (·.status) = some .queued := by
  induction messages with
  | nil => simp at h
  | cons m ms ih =>
    rw [List.map_cons, List.pairwise_cons] at order
    rw [List.find?_cons]
    by_cases e : m.seq = n
    · simp only [e, decide_true, Option.map_some]
      by_cases q : m.status = .queued
      · rw [q]
      · simp only [List.filter_cons, q, decide_false] at h
        obtain ⟨k, mem, same⟩ := List.mem_map.mp h
        have := order.1 k.seq (List.mem_map_of_mem (List.mem_filter.mp mem).1)
        omega
    · simp only [e, decide_false]
      apply ih order.2
      by_cases q : m.status = .queued
      · simp only [List.filter_cons, q, decide_true, ite_true, List.map_cons, List.mem_cons] at h
        exact h.resolve_left (fun k => e k.symm)
      · simpa [List.filter_cons, q] using h

/-- While the claimer alone holds the lease, the sender reads its message as claimed or answered. -/
def Held (l : Log) (p n : Nat) : Prop :=
  l.based = true ∧ (∃ until_, l.lease = some (p, until_)) ∧
    (statusOf l n = some .claimed ∨ statusOf l n = some .answered)

theorem held_step (l : Log) (row : Row) (p n : Nat) (h : Held l p n)
    (own : ∀ owner until_ waiting, row = .lease owner until_ waiting → owner = p) :
    Held (ingest l row) p n := by
  obtain ⟨based, ⟨until_, holds⟩, status⟩ := h
  unfold statusOf at status
  cases row with
  | lease owner deadline waiting =>
    have same := own owner deadline waiting rfl
    subst same
    refine ⟨rfl, ⟨deadline, rfl⟩, ?_⟩
    have still : ∀ k : Log, k.lease = l.lease → strand k owner l.messages = l.messages := by
      intro k e; unfold strand; rw [e, holds]; cases k.mine <;> simp
    simp only [statusOf, ingest, based, ite_true]
    rw [still]
    · exact status
    · rfl
  | msg =>
    exact ⟨based, ⟨until_, holds⟩, status.imp (find_append _ _ _ _) (find_append _ _ _ _)⟩
  | unread => exact ⟨based, ⟨until_, holds⟩, status⟩
  | claim seq | withdraw seq | answer seq =>
    refine ⟨based, ⟨until_, holds⟩, ?_⟩
    simp only [statusOf, ingest, find_settle]
    rcases status with s | s <;> rw [s] <;> simp <;>
      first
        | (split <;> simp_all)
        | exact (Decidable.em _).symm

theorem held_view (rows : List Row) (l : Log) (p n : Nat) (h : Held l p n)
    (own : ∀ owner until_ waiting, .lease owner until_ waiting ∈ rows → owner = p) :
    Held (view l rows) p n := by
  induction rows generalizing l with
  | nil => exact h
  | cons row rows ih =>
    apply ih _ (held_step l row p n h fun o u w e => own o u w (by simp [e]))
    exact fun o u w m => own o u w (List.mem_cons_of_mem _ m)

/-- X5: a sender that reads its message as lost while another process holds the lease misses no
answer, since no process may answer the message then. By `decided_once` it stays lost, so the
sender queues it again at once. -/
theorem lost_has_no_answer (rows : List Row) (me p n : Nat)
    (lost : statusOf (view { me, mine := some n } rows) n = some .lost) :
    ¬ Answerable rows p n := by
  rintro ⟨before, after, rfl, waits, ⟨until_, holds⟩, own⟩
  let reader : Log := { me, mine := some n }
  have start : Ascends reader := ⟨rfl, by simp [reader], by simp [reader]⟩
  have seen := ascends_view before reader start
  have waiting : n ∈ queued (view reader before) := by
    rw [same_queue before reader (fresh 0) rfl rfl rfl rfl]; exact waits
  have first : statusOf (view reader before) n = some .queued :=
    find_queued _ _ seen.2.1 waiting
  have lease : (view reader before).lease = some (p, until_) := by
    rw [lease_same before reader (fresh 0) rfl]; exact holds
  have held : Held (ingest (view reader before) (.claim n)) p n := by
    refine ⟨seen.1, ⟨until_, lease⟩, Or.inl ?_⟩
    unfold statusOf at first
    simp only [statusOf, ingest, find_settle, first, Option.map_some]
    simp
  have last := (held_view after _ p n held own).2.2
  have same : view reader (before ++ .claim n :: after) =
      view (ingest (view reader before) (.claim n)) after := by simp [view]
  rw [show ({ me, mine := some n } : Log) = reader from rfl, same] at lost
  rcases last with s | s <;> rw [s] at lost <;> simp at lost

/-! ## A reader may start at a lease row -/

theorem join_all (position : Nat) (waiting : List Nat) (messages : List Message)
    (ascends : waiting.Pairwise (· < ·)) (within : ∀ n ∈ waiting, n ≤ position)
    (above : ∀ m ∈ messages, ∀ n ∈ waiting, m.seq < n) :
    waiting.foldl (join position) messages = messages ++ waiting.map ({ seq := · }) := by
  induction waiting generalizing messages with
  | nil => simp
  | cons w ws ih =>
    obtain ⟨first, rest⟩ := List.pairwise_cons.mp ascends
    have joined : join position messages w = messages ++ [{ seq := w }] := by
      unfold join
      have all : messages.all (·.seq < w) = true := by
        simp only [List.all_eq_true, decide_eq_true_eq]
        exact fun m k => above m k w List.mem_cons_self
      rw [ite_eq_left ⟨within w List.mem_cons_self, all⟩]
    rw [List.foldl_cons, joined, ih _ rest (fun n m => within n (List.mem_cons_of_mem _ m)) ?_]
    · simp
    · intro m k n j
      rcases List.mem_append.mp k with k | k
      · exact above m k n (List.mem_cons_of_mem _ j)
      · simp at k; subst k; exact first n j

/-- A reader that starts at any lease row of a written log sees the same messages wait as one that
read every row, for any rows after it. -/
theorem base_agrees (limit : Nat) (before after : List Row) (p owner until_ : Nat)
    (waiting : List Nat) (h : Written limit before)
    (allowed : Allowed limit before p (.lease owner until_ waiting)) (me : Nat) :
    queued (view { me, length := before.length, based := false }
        (.lease owner until_ waiting :: after)) =
      waitingAfter (before ++ .lease owner until_ waiting :: after) := by
  obtain ⟨_, names, _⟩ := allowed
  obtain ⟨ascends, within, _, _⟩ := written_inOrder limit before h
  have base := read_based before (fresh 0) rfl
  have full := queued_ingest (view (fresh 0) before) (.lease owner until_ waiting) base.1
  unfold waitingAfter
  rw [show view (fresh 0) (before ++ .lease owner until_ waiting :: after) =
    view (ingest (view (fresh 0) before) (.lease owner until_ waiting)) after by simp [view]]
  rw [show view { me, length := before.length, based := false }
      (.lease owner until_ waiting :: after) =
    view (ingest { me, length := before.length, based := false }
      (.lease owner until_ waiting)) after by simp [view]]
  apply same_queue
  · simp [ingest]
  · exact full.2.1
  · rw [full.2.2, base.2]; simp [ingest, fresh]
  · rw [full.1]
    simp only [waits, queued, ingest, strand]
    rw [ite_eq_right (by simp), join_all _ _ _ (by rw [names]; exact ascends)
      (by rw [names]; exact within) (by simp)]
    have all : ∀ ns : List Nat, ((ns.map (fun n => ({ seq := n } : Message))).filter
        (·.status = .queued)).map (·.seq) = ns := by
      intro ns; induction ns with
      | nil => rfl
      | cons n ns ih => simp_all
    simp only [List.nil_append]
    rw [all, names]
    rfl

/-! ## The executable model

`lean --run Inbox_log.lean CASES` reads one case per line: the process, the position that it starts
at, the seq of its own message, and then rows and `own` checks. It prints the view after each. -/

def parseNats (t : String) : Option (List Nat) :=
  if t = "" then some [] else (t.splitOn ",").mapM String.toNat?

def parseRow (t : String) : Option Row :=
  match t.splitOn ":" with
  | ["lease", owner, until_, waiting] => do
    return .lease (← owner.toNat?) (← until_.toNat?) (← parseNats waiting)
  | ["msg"] => some .msg
  | ["claim", n] => n.toNat?.map .claim
  | ["withdraw", n] => n.toNat?.map .withdraw
  | ["answer", n] => n.toNat?.map .answer
  | ["unread"] => some .unread
  | _ => none

def Status.name : Status → String
  | .queued => "queued" | .claimed => "claimed" | .withdrawn => "withdrawn"
  | .answered => "answered" | .lost => "lost"

def bit (b : Bool) : String := if b then "1" else "0"

/-- The view at time 1000, which half of the deadlines in the cases have passed. -/
def render (l : Log) (mine : Nat) : String :=
  let holder := match l.lease with
    | some (owner, until_) => if until_ ≤ 1000 then "free" else if owner = l.me then "mine" else "other"
    | none => "free"
  let status := ((statusOf l mine).map Status.name).getD "none"
  let may := !l.taken && holder ≠ "other"
  s!"{l.length},{holder},{bit may},{status},{",".intercalate ((queued l).map toString)}"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some me := (tokens[0]?).bind String.toNat? | return "bad process"
  let some start := (tokens[1]?).bind String.toNat? | return "bad position"
  let some mine := (tokens[2]?).bind String.toNat? | return "bad seq"
  let mut l : Log := { me, mine := some mine, length := start, based := start = 0 }
  let mut out := ""
  for t in tokens.drop 3 do
    if t = "own" then
      let (next, now) := owned l
      l := next
      out := out ++ bit now ++ " "
    else
      let some row := parseRow t | return s!"bad row {t}"
      l := ingest l row
      out := out ++ render l mine ++ " "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Inbox_log.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
