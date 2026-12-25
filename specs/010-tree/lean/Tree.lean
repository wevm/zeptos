/-
The laws of the agent tree, for every shape, policy, limit and run. `Tree.tla` model-checks them
with at most 4 nodes. This file proves them with no bound, in core Lean with no library.

`step` is `step` of `src/core/tree.zig`, rule for rule. The table is a function from ids, of which
the first `count` exist. `Good` holds what every reachable table keeps: E1, E2, E5 and E6. Two
results speak about more than one step. `close_spares_line` shows that no policy lets an agent
close itself or an ancestor, and `subtree_within_grant` derives the bound of a whole subtree from
the local budget rule. `tests/labs/tree_model_lab.zig` compares `step` here with the Zig code.
-/

inductive Status where
  | pending | running | completed | interrupted | failed | closing | closed
  deriving DecidableEq, Repr

def Status.isOpen : Status → Bool
  | .closing | .closed => false
  | _ => true

def Status.started : Status → Bool
  | .closing | .closed | .pending => false
  | _ => true

/-- One agent. The root is id 0, and its `parent` has no meaning. -/
structure Node where
  parent : Nat := 0
  depth : Nat := 0
  status : Status := .pending
  parked : Bool := false
  unread : Nat := 0
  live : Nat := 0
  grant : Nat := 0
  spent : Nat := 0
  held : Nat := 0
  revision : Nat := 0
  routed : Nat := 0
  deriving DecidableEq

structure Rule where
  max_up : Nat := 0
  max_down : Nat := 255

inductive Action where
  | delegate | interrupt | close | budget
  deriving DecidableEq

structure Policy where
  delegate : Rule := {}
  interrupt : Rule := {}
  close : Rule := {}
  budget : Rule := {}

def Policy.rule (p : Policy) : Action → Rule
  | .delegate => p.delegate
  | .interrupt => p.interrupt
  | .close => p.close
  | .budget => p.budget

/-- E4: `down` is at least 1 under every policy. -/
def Policy.allows (p : Policy) (action : Action) (up down : Nat) : Bool :=
  if down = 0 then false
  else decide (up ≤ (p.rule action).max_up) && decide (down ≤ (p.rule action).max_down)

/-- What a host sets: the deepest node, the unread messages of a node, the resident nodes at one
depth, and the slots of the table. -/
structure Limits where
  depth : Nat
  unread : Nat
  width : Nat
  slots : Nat

structure Tree where
  node : Nat → Node
  count : Nat := 1
  limits : Limits
  policy : Policy := {}

inductive Caller where
  | host
  | agent (id : Nat)
  deriving DecidableEq

inductive Refusal where
  | unknown | unauthorized | not_running | too_deep | over_budget | capacity | full
  | not_started | closing | unread_full | self | busy
  deriving DecidableEq, Repr

inductive Outcome where
  | completed | interrupted | failed

def Outcome.status : Outcome → Status
  | .completed => .completed
  | .interrupted => .interrupted
  | .failed => .failed

inductive Event where
  | spawn (caller : Caller) (parent grant : Nat)
  | start (id : Nat)
  | message (sender : Caller) (target : Nat)
  | read (id : Nat) (pending : List Nat)
  | finish (id : Nat) (outcome : Outcome)
  | deliver (id : Nat) (known : Bool)
  | routed (id revision : Nat)
  | recover (id : Nat)
  | spend (id units : Nat)
  | budget (caller : Caller) (id grant : Nat)
  | interrupt (caller : Caller) (id : Nat)
  | close (caller : Caller) (id : Nat)
  | stop_next
  | stopped (id : Nat)

inductive Plan where
  | none
  | refused (why : Refusal)
  | created (id : Nat)
  | admit
  | existing
  | take (seq : Nat)
  | route (revision : Nat)
  | interrupt
  | close
  | stop (id : Nat)
  | dropped (messages : Nat)
  deriving DecidableEq

/-! ## Kinship -/

/-- The node `k` steps above `x`. -/
def Tree.above (t : Tree) (x : Nat) : Nat → Nat
  | 0 => x
  | k + 1 => (t.node (t.above x k)).parent

/-- `a` is a strict ancestor of `b`, which walks at most `depth b` parents. -/
def Tree.isAncestor (t : Tree) (a b : Nat) : Bool :=
  (List.range (t.node b).depth).any fun k => t.above b (k + 1) == a

/-- Where two nodes of one depth meet, after at most `fuel` steps up. -/
def Tree.meet (t : Tree) : Nat → Nat → Nat → Nat
  | 0, x, _ => x
  | fuel + 1, x, y =>
    if x = y then x else t.meet fuel (t.node x).parent (t.node y).parent

/-- The steps up from `a` to its deepest common ancestor with `b`, and down from there to `b`. -/
def Tree.relation (t : Tree) (a b : Nat) : Nat × Nat :=
  let da := (t.node a).depth
  let db := (t.node b).depth
  let low := min da db
  let top := (t.node (t.meet low (t.above a (da - low)) (t.above b (db - low)))).depth
  (da - top, db - top)

def Tree.allows (t : Tree) (action : Action) (caller : Caller) (target : Nat) : Bool :=
  match caller with
  | .host => true
  | .agent c =>
    if t.count ≤ c ∨ t.count ≤ target then false
    else t.policy.allows action (t.relation c target).1 (t.relation c target).2

/-! ## The step -/

def Tree.set (t : Tree) (i : Nat) (n : Node) : Tree :=
  { t with node := fun j => if j = i then n else t.node j }

def Tree.resident (t : Tree) (depth : Nat) : Nat :=
  ((List.range t.count).filter fun i =>
    i ≠ 0 ∧ (t.node i).depth = depth ∧ (t.node i).status.isOpen ∧ (t.node i).parked = false).length

def Tree.ready (t : Tree) (caller : Caller) (parent : Nat) : Bool :=
  match caller with
  | .host => (t.node parent).status.started
  | .agent _ => (t.node parent).status = .running

def Tree.mark (t : Tree) (id : Nat) : Tree :=
  { t with node := fun i =>
      if i < t.count ∧ (t.node i).status.isOpen = true ∧ (i = id ∨ t.isAncestor id i = true)
      then { t.node i with status := .closing } else t.node i }

def refuse (t : Tree) (why : Refusal) : Tree × Plan := (t, .refused why)

def spawn (t : Tree) (caller : Caller) (p grant : Nat) : Tree × Plan :=
  let parent := t.node p
  if t.count ≤ p then refuse t .unknown
  else if caller ≠ .host ∧ caller ≠ .agent p then refuse t .unauthorized
  else if t.ready caller p = false then refuse t .not_running
  else if t.limits.depth ≤ parent.depth then refuse t .too_deep
  else if parent.grant - parent.spent - parent.held < grant then refuse t .over_budget
  else if t.limits.width ≤ t.resident (parent.depth + 1) then refuse t .capacity
  else if t.limits.slots ≤ t.count then refuse t .full
  else
    let child : Node := { parent := p, depth := parent.depth + 1, grant }
    let paid := { parent with held := parent.held + grant, live := parent.live + 1 }
    ({ (t.set p paid).set t.count child with count := t.count + 1 }, .created t.count)

def message (t : Tree) (sender : Caller) (target : Nat) : Tree × Plan :=
  let deliverable : Tree × Plan :=
    let node := t.node target
    if t.count ≤ target then refuse t .unknown
    else if node.status.isOpen = false then refuse t .closing
    else if node.status = .pending then refuse t .not_started
    else if t.limits.unread ≤ node.unread then refuse t .unread_full
    else (t.set target { node with unread := node.unread + 1 }, .admit)
  match sender with
  | .host => deliverable
  | .agent s =>
    if s = target then refuse t .self
    else if t.count ≤ s then refuse t .unknown
    else if (t.node s).status ≠ .running then refuse t .not_running
    else deliverable

def setBudget (t : Tree) (caller : Caller) (id grant : Nat) : Tree × Plan :=
  let node := t.node id
  let parent := t.node node.parent
  if t.count ≤ id then refuse t .unknown
  else if t.allows .budget caller id = false then refuse t .unauthorized
  else if node.status.isOpen = false then refuse t .closing
  else if grant < node.spent + node.held then refuse t .over_budget
  else if id = 0 then (t.set id { node with grant }, .none)
  else if parent.grant < parent.spent + (parent.held - node.grant) + grant then
    refuse t .over_budget
  else
    let paid := { parent with held := parent.held - node.grant + grant }
    ((t.set node.parent paid).set id { node with grant }, .none)

def close (t : Tree) (caller : Caller) (id : Nat) : Tree × Plan :=
  if t.count ≤ id then refuse t .unknown
  else if caller = .agent id then refuse t .self
  else if t.allows .close caller id = false then refuse t .unauthorized
  else if (match caller with
      | .host => false
      | .agent c => decide ((t.node c).status ≠ .running)) = true then refuse t .not_running
  else if (t.node id).status.isOpen = false then refuse t .closing
  else (t.mark id, .close)

def stopped (t : Tree) (id : Nat) : Tree × Plan :=
  let node := t.node id
  if t.count ≤ id then refuse t .unknown
  else if node.status ≠ .closing ∨ node.live ≠ 0 then refuse t .busy
  else
    let ended := t.set id { node with status := .closed, unread := 0 }
    if id = 0 then (ended, .dropped node.unread)
    else
      let parent := t.node node.parent
      let paid := { parent with
        held := parent.held - node.grant
        spent := parent.spent + node.spent
        live := parent.live - 1 }
      (ended.set node.parent paid, .dropped node.unread)

def step (t : Tree) (e : Event) : Tree × Plan :=
  match e with
  | .spawn caller parent grant => spawn t caller parent grant
  | .start id =>
    if t.count ≤ id then refuse t .unknown
    else if (t.node id).status ≠ .pending then refuse t .busy
    else (t.set id { t.node id with status := .running }, .none)
  | .message sender target => message t sender target
  | .read id pending =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else match pending with
      | [] => (t, .none)
      | first :: rest =>
        if node.status.started = false ∨ node.unread = 0 then (t, .none)
        else (t.set id { node with unread := node.unread - 1, status := .running },
          .take (rest.foldl min first))
  | .finish id outcome =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else if node.status ≠ .running then refuse t .busy
    else (t.set id { node with status := outcome.status, revision := node.revision + 1 },
      if id = 0 then .none else .route (node.revision + 1))
  | .deliver id known =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else if id = 0 ∨ node.revision ≤ node.routed then refuse t .busy
    else if (t.node node.parent).status.isOpen = false then refuse t .closing
    else (t, if known then .existing else .admit)
  | .routed id revision =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else (t.set id { node with routed := max node.routed (min revision node.revision) }, .none)
  | .recover id =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else if id = 0 ∨ node.revision ≤ node.routed then (t, .none)
    else (t, .route node.revision)
  | .spend id units =>
    let node := t.node id
    if t.count ≤ id then refuse t .unknown
    else if node.status ≠ .running then refuse t .not_running
    else if node.grant - node.spent - node.held < units then refuse t .over_budget
    else (t.set id { node with spent := node.spent + units }, .none)
  | .budget caller id grant => setBudget t caller id grant
  | .interrupt caller id =>
    if t.count ≤ id then refuse t .unknown
    else if caller = .agent id then refuse t .self
    else if t.allows .interrupt caller id = false then refuse t .unauthorized
    else if (t.node id).status ≠ .running then refuse t .not_running
    else (t, .interrupt)
  | .close caller id => close t caller id
  | .stop_next =>
    match (List.range t.count).find? fun i =>
        (t.node i).status = .closing ∧ (t.node i).live = 0 with
    | some i => (t, .stop i)
    | none => (t, .none)
  | .stopped id => stopped t id

/-- A tree whose root runs with `budget`. -/
def initial (limits : Limits) (policy : Policy) (budget : Nat) : Tree :=
  { node := fun i => if i = 0 then { status := .running, grant := budget } else {}
    limits, policy }

def run (t : Tree) : List Event → Tree
  | [] => t
  | e :: es => run (step t e).1 es

/-! ## Sums over the table -/

def sumTo (f : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => sumTo f n + f n

theorem sumTo_congr {f g : Nat → Nat} {n : Nat} (h : ∀ i, i < n → f i = g i) :
    sumTo f n = sumTo g n := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [sumTo]; rw [ih fun i hi => h i (by omega), h n (by omega)]

theorem sumTo_le {f g : Nat → Nat} {n : Nat} (h : ∀ i, i < n → f i ≤ g i) :
    sumTo f n ≤ sumTo g n := by
  induction n with
  | zero => exact Nat.le_refl _
  | succ n ih =>
    have := ih fun i hi => h i (by omega)
    have := h n (by omega)
    simp only [sumTo]; omega

theorem sumTo_add (f g : Nat → Nat) (n : Nat) :
    sumTo (fun i => f i + g i) n = sumTo f n + sumTo g n := by
  induction n with
  | zero => rfl
  | succ n ih => simp only [sumTo]; omega

/-- One changed term moves the sum by its change. -/
theorem sumTo_change {f g : Nat → Nat} {n i : Nat} (hi : i < n)
    (h : ∀ j, j < n → j ≠ i → g j = f j) : sumTo g n + f i = sumTo f n + g i := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [sumTo]
    by_cases same : i = n
    · subst same
      have := sumTo_congr (f := g) (g := f) (n := i) fun j hj => h j (by omega) (by omega)
      omega
    · have := ih (by omega) fun j hj => h j (by omega)
      have := h n (by omega) (by omega)
      omega

theorem term_le_sumTo {f : Nat → Nat} {n i : Nat} (hi : i < n) : f i ≤ sumTo f n := by
  induction n with
  | zero => omega
  | succ n ih =>
    simp only [sumTo]
    by_cases same : i = n
    · subst same; omega
    · have := ih (by omega); omega

/-- `x` of each child of `p` that is not closed. -/
def Tree.openChild (t : Tree) (x : Node → Nat) (p i : Nat) : Nat :=
  if i ≠ 0 ∧ (t.node i).parent = p ∧ (t.node i).status ≠ .closed then x (t.node i) else 0

/-- The sum of `x` over the children of `p` that are not closed. -/
def Tree.openSum (t : Tree) (x : Node → Nat) (p : Nat) : Nat := sumTo (t.openChild x p) t.count

/-! ## What every reachable table keeps -/

structure Good (t : Tree) : Prop where
  root : 0 < t.count ∧ (t.node 0).depth = 0
  /-- E1. -/
  shape : ∀ i, 0 < i → i < t.count → (t.node i).parent < i ∧
    (t.node i).depth = (t.node (t.node i).parent).depth + 1 ∧ (t.node i).depth ≤ t.limits.depth
  /-- E2. -/
  unread : ∀ i, i < t.count → (t.node i).unread ≤ t.limits.unread
  /-- E5: a closed node holds no message. -/
  empty : ∀ i, i < t.count → (t.node i).status = .closed → (t.node i).unread = 0
  /-- E5: a node under a closing or closed one is closing or closed too. -/
  shut : ∀ i, 0 < i → i < t.count → (t.node (t.node i).parent).status.isOpen = false →
    (t.node i).status.isOpen = false
  /-- E5: a node closes only after its children. -/
  leaves : ∀ i, 0 < i → i < t.count → (t.node (t.node i).parent).status = .closed →
    (t.node i).status = .closed
  live : ∀ i, i < t.count → (t.node i).live = t.openSum (fun _ => 1) i
  /-- E6: what a node holds is what it granted its children that are not closed. -/
  held : ∀ i, i < t.count → (t.node i).held = t.openSum Node.grant i
  /-- E6. -/
  budget : ∀ i, i < t.count → (t.node i).spent + (t.node i).held ≤ (t.node i).grant
  /-- E3. -/
  routed : ∀ i, i < t.count → (t.node i).routed ≤ (t.node i).revision

theorem good_initial (limits : Limits) (policy : Policy) (budget : Nat) :
    Good (initial limits policy budget) := by
  constructor <;> intros <;>
    simp_all [initial, Tree.openSum, sumTo, Tree.openChild] <;> omega

/-- An event that keeps the shape, the grants and who is closed keeps the laws. -/
theorem good_touch {t u : Tree} (h : Good t) (hc : u.count = t.count) (hl : u.limits = t.limits)
    (same : ∀ i, (u.node i).parent = (t.node i).parent ∧ (u.node i).depth = (t.node i).depth ∧
      (u.node i).live = (t.node i).live ∧ (u.node i).grant = (t.node i).grant ∧
      (u.node i).held = (t.node i).held ∧
      ((u.node i).status = .closed ↔ (t.node i).status = .closed))
    (mail : ∀ i, i < t.count → (u.node i).unread ≤ t.limits.unread ∧
      ((t.node i).status = .closed → (u.node i).unread = 0))
    (money : ∀ i, i < t.count → (u.node i).spent + (t.node i).held ≤ (t.node i).grant)
    (route : ∀ i, i < t.count → (u.node i).routed ≤ (u.node i).revision)
    (shut : ∀ i, 0 < i → i < t.count → (u.node (t.node i).parent).status.isOpen = false →
      (u.node i).status.isOpen = false) : Good u := by
  have sum : ∀ (x : Node → Nat), (∀ i, x (u.node i) = x (t.node i)) →
      ∀ p, u.openSum x p = t.openSum x p := by
    intro x hx p
    unfold Tree.openSum
    rw [hc]
    refine sumTo_congr fun i _ => ?_
    simp only [Tree.openChild, (same i).1, (same i).2.2.2.2.2, hx i, ne_eq]
  constructor
  · rw [hc, (same 0).2.1]; exact h.root
  · intro i h0 hi
    rw [hc] at hi
    rw [(same i).1, (same i).2.1, (same _).2.1, hl]
    exact h.shape i h0 hi
  · intro i hi; rw [hc] at hi; rw [hl]; exact (mail i hi).1
  · intro i hi hs; rw [hc] at hi; exact (mail i hi).2 ((same i).2.2.2.2.2.1 hs)
  · intro i h0 hi; rw [hc] at hi; rw [(same i).1]; exact shut i h0 hi
  · intro i h0 hi hs
    rw [hc] at hi; rw [(same i).1] at hs
    exact (same i).2.2.2.2.2.2 (h.leaves i h0 hi ((same _).2.2.2.2.2.1 hs))
  · intro i hi; rw [hc] at hi; rw [(same i).2.2.1, sum _ fun _ => rfl]; exact h.live i hi
  · intro i hi
    rw [hc] at hi
    rw [(same i).2.2.2.2.1, sum _ fun i => (same i).2.2.2.1]
    exact h.held i hi
  · intro i hi; rw [hc] at hi; rw [(same i).2.2.2.2.1, (same i).2.2.2.1]; exact money i hi
  · intro i hi; rw [hc] at hi; exact route i hi

/-- `good_touch` for one changed node that stays as open as it was. -/
theorem good_set {t : Tree} (h : Good t) {id : Nat} {n : Node} (hi : id < t.count)
    (same : n.parent = (t.node id).parent ∧ n.depth = (t.node id).depth ∧
      n.live = (t.node id).live ∧ n.grant = (t.node id).grant ∧ n.held = (t.node id).held)
    (closed : n.status = .closed ↔ (t.node id).status = .closed)
    (opened : n.status.isOpen = (t.node id).status.isOpen)
    (mail : n.unread ≤ t.limits.unread ∧ (n.status = .closed → n.unread = 0))
    (money : n.spent + (t.node id).held ≤ (t.node id).grant)
    (route : n.routed ≤ n.revision) : Good (t.set id n) := by
  refine good_touch h rfl rfl ?_ ?_ ?_ ?_ ?_
  · intro i; simp only [Tree.set]; split
    · next e => subst e; exact ⟨same.1, same.2.1, same.2.2.1, same.2.2.2.1, same.2.2.2.2, closed⟩
    · simp
  · intro i hi; simp only [Tree.set]; split
    · next e => subst e; exact ⟨mail.1, fun hs => mail.2 (closed.2 hs)⟩
    · exact ⟨h.unread i hi, h.empty i hi⟩
  · intro i hi; simp only [Tree.set]; split
    · next e => subst e; exact money
    · exact h.budget i hi
  · intro i hi; simp only [Tree.set]; split
    · exact route
    · exact h.routed i hi
  · intro i h0 hi
    have := h.shut i h0 hi
    simp only [Tree.set]
    split <;> split <;> simp_all

/-! ## Ancestors -/

theorem above_step (t : Tree) (x k : Nat) : t.above (t.node x).parent k = t.above x (k + 1) := by
  induction k with
  | zero => rfl
  | succ k ih => simp only [Tree.above] at *; rw [ih]

theorem above_add (t : Tree) (x j k : Nat) : t.above (t.above x j) k = t.above x (j + k) := by
  induction k with
  | zero => rfl
  | succ k ih => exact congrArg (fun y => (t.node y).parent) ih

/-- Within its depth, a walk up stays in the table and rises by one level a step. -/
theorem above_depth {t : Tree} (h : Good t) {x : Nat} (hx : x < t.count) :
    ∀ k, k ≤ (t.node x).depth →
      t.above x k < t.count ∧ (t.node (t.above x k)).depth + k = (t.node x).depth := by
  intro k
  induction k with
  | zero => intro _; exact ⟨hx, rfl⟩
  | succ k ih =>
    intro hk
    have ⟨a, b⟩ := ih (by omega)
    have zero : t.above x k ≠ 0 := by
      intro e; have := h.root.2; rw [e] at b; omega
    have := h.shape _ (by omega) a
    simp only [Tree.above]
    omega

theorem depth_zero {t : Tree} (h : Good t) {x : Nat} (hx : x < t.count)
    (hd : (t.node x).depth = 0) : x = 0 := by
  by_cases e : x = 0
  · exact e
  · have := h.shape x (by omega) hx; omega

/-- Two nodes of one depth meet at an ancestor of both. -/
theorem meet_above {t : Tree} (h : Good t) : ∀ fuel x y, x < t.count → y < t.count →
    (t.node x).depth = (t.node y).depth → (t.node x).depth ≤ fuel →
    ∃ k, k ≤ (t.node x).depth ∧ t.meet fuel x y = t.above x k ∧ t.meet fuel x y = t.above y k := by
  intro fuel
  induction fuel with
  | zero =>
    intro x y hx hy hd hf
    have ex := depth_zero h hx (by omega)
    have ey := depth_zero h hy (by omega)
    subst ex; subst ey
    exact ⟨0, by omega, rfl, rfl⟩
  | succ fuel ih =>
    intro x y hx hy hd hf
    unfold Tree.meet
    split
    · next e => subst e; exact ⟨0, by omega, rfl, rfl⟩
    · next ne =>
      have x0 : x ≠ 0 := by
        intro e; subst e
        exact ne (depth_zero h hy (by have := h.root.2; omega)).symm
      have y0 : y ≠ 0 := by
        intro e; subst e
        exact ne (depth_zero h hx (by have := h.root.2; omega))
      have sx := h.shape x (by omega) hx
      have sy := h.shape y (by omega) hy
      obtain ⟨k, hk, a, b⟩ := ih (t.node x).parent (t.node y).parent (by omega) (by omega)
        (by omega) (by omega)
      refine ⟨k + 1, by omega, ?_, ?_⟩
      · rw [a, above_step]
      · rw [b, above_step]

/-- `a` is `b` or one of its ancestors. -/
def Tree.over (t : Tree) (a b : Nat) : Prop := ∃ k, k ≤ (t.node b).depth ∧ t.above b k = a

/-- `relation` names a common ancestor of both nodes by its two distances. -/
theorem relation_meets {t : Tree} (h : Good t) {a b : Nat} (ha : a < t.count) (hb : b < t.count) :
    ∃ m, t.above a (t.relation a b).1 = m ∧ t.above b (t.relation a b).2 = m ∧
      (t.relation a b).1 ≤ (t.node a).depth ∧ (t.relation a b).2 ≤ (t.node b).depth := by
  have x := above_depth h ha ((t.node a).depth - min (t.node a).depth (t.node b).depth) (by omega)
  have y := above_depth h hb ((t.node b).depth - min (t.node a).depth (t.node b).depth) (by omega)
  obtain ⟨k, hk, p, q⟩ := meet_above h (min (t.node a).depth (t.node b).depth) _ _ x.1 y.1
    (by omega) (by omega)
  have da := above_depth h x.1 k hk
  refine ⟨t.meet (min (t.node a).depth (t.node b).depth)
      (t.above a ((t.node a).depth - min (t.node a).depth (t.node b).depth))
      (t.above b ((t.node b).depth - min (t.node a).depth (t.node b).depth)), ?_, ?_, ?_, ?_⟩
  · conv => rhs; rw [p, above_add]
    simp only [Tree.relation, p]
    congr 1; omega
  · conv => rhs; rw [q, above_add]
    simp only [Tree.relation, p]
    congr 1; omega
  · simp only [Tree.relation]; omega
  · simp only [Tree.relation]; omega

/-- A node that is the caller or its ancestor is no step down from it. -/
theorem over_is_not_down {t : Tree} (h : Good t) {a b : Nat} (ha : a < t.count)
    (up : t.over b a) : (t.relation a b).2 = 0 := by
  obtain ⟨k, hk, rfl⟩ := up
  have d := above_depth h ha k hk
  have low : min (t.node a).depth (t.node (t.above a k)).depth = (t.node (t.above a k)).depth := by
    omega
  have same : (t.node a).depth - (t.node (t.above a k)).depth = k := by omega
  simp only [Tree.relation, low, same, Nat.sub_self, Tree.above]
  have : ∀ fuel x, t.meet fuel x x = x := by intro fuel x; cases fuel <;> simp [Tree.meet]
  rw [this]; omega

/-- E4: no policy lets an agent act on itself or on one of its ancestors. -/
theorem allowed_is_below {t : Tree} (h : Good t) {action : Action} {c target : Nat}
    (ok : t.allows action (.agent c) target = true) : ¬ t.over target c := by
  intro up
  simp only [Tree.allows] at ok
  split at ok
  · cases ok
  · next inside =>
    rw [over_is_not_down h (by omega) up] at ok
    simp [Policy.allows] at ok

/-- E4: with `max_up` 0, as by default, only a strict ancestor manages a node. -/
theorem default_is_ancestor {t : Tree} (h : Good t) {action : Action} {c target : Nat}
    (ok : t.allows action (.agent c) target = true) (strict : (t.policy.rule action).max_up = 0) :
    t.over c target ∧ c ≠ target := by
  have below := allowed_is_below h ok
  simp only [Tree.allows] at ok
  split at ok
  · cases ok
  · next inside =>
    simp only [Policy.allows] at ok
    split at ok
    · cases ok
    · obtain ⟨m, up, down, _, low⟩ := relation_meets h (a := c) (b := target) (by omega) (by omega)
      have none : (t.relation c target).1 = 0 := by simp [strict] at ok; omega
      rw [none] at up
      simp only [Tree.above] at up
      subst up
      refine ⟨⟨_, low, down⟩, ?_⟩
      intro e; subst e
      exact below ⟨0, by omega, rfl⟩

theorem isAncestor_iff {t : Tree} {a b : Nat} :
    t.isAncestor a b = true ↔ ∃ k, k < (t.node b).depth ∧ t.above b (k + 1) = a := by
  simp [Tree.isAncestor]

/-! ## Each event keeps the laws -/

theorem isOpen_mono {s : Status} : s.isOpen = false ↔ s = .closing ∨ s = .closed := by
  cases s <;> simp [Status.isOpen]

theorem started_open {s : Status} (h : s.started = true) :
    s.isOpen = true ∧ s ≠ .closed ∧ s ≠ .closing := by
  cases s <;> simp_all [Status.started, Status.isOpen]

/-- `good_set` for an event that moves an open node between open statuses. -/
theorem good_open {t : Tree} (h : Good t) {id : Nat} {n : Node} (hi : id < t.count)
    (same : n.parent = (t.node id).parent ∧ n.depth = (t.node id).depth ∧
      n.live = (t.node id).live ∧ n.grant = (t.node id).grant ∧ n.held = (t.node id).held)
    (was : (t.node id).status.isOpen = true) (now : n.status.isOpen = true)
    (mail : n.unread ≤ t.limits.unread)
    (money : n.spent + (t.node id).held ≤ (t.node id).grant)
    (route : n.routed ≤ n.revision) : Good (t.set id n) := by
  have a : n.status ≠ .closed := by intro e; rw [e] at now; cases now
  have b : (t.node id).status ≠ .closed := by intro e; rw [e] at was; cases was
  exact good_set h hi same (by simp [a, b]) (by rw [was, now]) ⟨mail, fun e => absurd e a⟩
    money route

theorem good_message {t : Tree} (h : Good t) (sender : Caller) (target : Nat) :
    Good (message t sender target).1 := by
  unfold message refuse
  have go : ∀ u, u < t.count → (t.node u).status.isOpen = true →
      (t.node u).unread < t.limits.unread →
      Good (t.set u { t.node u with unread := (t.node u).unread + 1 }) := by
    intro u hu o m
    exact good_open h hu ⟨rfl, rfl, rfl, rfl, rfl⟩ o o m (h.budget u hu) (h.routed u hu)
  cases sender <;> simp only <;> (repeat' split) <;> first
    | exact h
    | (apply go <;> simp_all <;> omega)

/-- A close marks the node and what is below it, so no open node is left under a closing one. -/
theorem good_mark {t : Tree} (h : Good t) (id : Nat) : Good (t.mark id) := by
  have keep : ∀ i, ((t.mark id).node i).status = .closed ↔ (t.node i).status = .closed := by
    intro i; simp only [Tree.mark]; split
    · next m => simp only [reduceCtorEq, false_iff]; intro e; simp [e, Status.isOpen] at m
    · simp
  refine good_touch h rfl rfl ?_ ?_ ?_ ?_ ?_
  · intro i
    refine ⟨?_, ?_, ?_, ?_, ?_, keep i⟩ <;> simp only [Tree.mark] <;> split <;> rfl
  · intro i hi
    have : ((t.mark id).node i).unread = (t.node i).unread := by
      simp only [Tree.mark]; split <;> rfl
    rw [this]; exact ⟨h.unread i hi, h.empty i hi⟩
  · intro i hi
    have : ((t.mark id).node i).spent = (t.node i).spent := by
      simp only [Tree.mark]; split <;> rfl
    rw [this]; exact h.budget i hi
  · intro i hi
    have a : ((t.mark id).node i).routed = (t.node i).routed := by
      simp only [Tree.mark]; split <;> rfl
    have b : ((t.mark id).node i).revision = (t.node i).revision := by
      simp only [Tree.mark]; split <;> rfl
    rw [a, b]; exact h.routed i hi
  · intro i h0 hi closing
    have shape := h.shape i h0 hi
    simp only [Tree.mark] at closing ⊢
    split
    · rfl
    · next out =>
      split at closing
      · next marked =>
        by_cases o : (t.node i).status.isOpen = true
        · exfalso; apply out
          refine ⟨hi, o, Or.inr ?_⟩
          rw [isAncestor_iff]
          rcases marked.2.2 with e | below
          · exact ⟨0, by omega, e⟩
          · obtain ⟨k, hk, e⟩ := isAncestor_iff.1 below
            exact ⟨k + 1, by omega, by rw [← above_step]; exact e⟩
        · simpa using o
      · exact h.shut i h0 hi closing

theorem good_close {t : Tree} (h : Good t) (caller : Caller) (id : Nat) :
    Good (close t caller id).1 := by
  unfold close refuse
  repeat' split
  all_goals first | exact h | exact good_mark h id

/-- What one changed child adds to its parent's sum. -/
theorem openSum_change {t u : Tree} {x : Node → Nat} {i p : Nat} (hc : u.count = t.count)
    (hi : i < t.count) (h : ∀ j, j < t.count → j ≠ i → u.openChild x p j = t.openChild x p j) :
    u.openSum x p + t.openChild x p i = t.openSum x p + u.openChild x p i := by
  unfold Tree.openSum; rw [hc]; exact sumTo_change hi h

/-- One node more, under an open `p` with room for its grant. -/
theorem good_add {t u : Tree} (h : Good t) {p grant : Nat} (hp : p < t.count)
    (opened : (t.node p).status.isOpen = true) (deep : (t.node p).depth < t.limits.depth)
    (funds : (t.node p).spent + (t.node p).held + grant ≤ (t.node p).grant)
    (hc : u.count = t.count + 1) (hl : u.limits = t.limits)
    (new : u.node t.count = { parent := p, depth := (t.node p).depth + 1, grant })
    (same : ∀ j, j < t.count → (u.node j).parent = (t.node j).parent ∧
      (u.node j).depth = (t.node j).depth ∧ (u.node j).status = (t.node j).status ∧
      (u.node j).unread = (t.node j).unread ∧ (u.node j).grant = (t.node j).grant ∧
      (u.node j).spent = (t.node j).spent ∧ (u.node j).routed = (t.node j).routed ∧
      (u.node j).revision = (t.node j).revision ∧
      (u.node j).held = (t.node j).held + (if p = j then grant else 0) ∧
      (u.node j).live = (t.node j).live + if p = j then 1 else 0) : Good u := by
  have shut : (t.node p).status ≠ .closed := by intro e; rw [e] at opened; cases opened
  have zero : t.count ≠ 0 := by omega
  have sum : ∀ (x : Node → Nat), (∀ j, j < t.count → x (u.node j) = x (t.node j)) → ∀ i,
      u.openSum x i = sumTo (t.openChild x i) t.count + if p = i then x (u.node t.count) else 0 := by
    intro x hx i
    simp only [Tree.openSum, hc, sumTo]
    congr 1
    · refine sumTo_congr fun j hj => ?_
      simp only [Tree.openChild, (same j hj).1, (same j hj).2.2.1, hx j hj]
    · simp [Tree.openChild, new, zero]
  have none : ∀ x, sumTo (t.openChild x t.count) t.count = 0 := by
    intro x
    have : sumTo (t.openChild x t.count) t.count = sumTo (fun _ => 0) t.count := by
      refine sumTo_congr fun j hj => ?_
      simp only [Tree.openChild]
      split
      · next c => have := h.shape j (by omega) hj; omega
      · rfl
    rw [this]
    generalize t.count = n
    induction n with
    | zero => rfl
    | succ n ih => simp [sumTo, ih]
  constructor
  · rw [(same 0 h.root.1).2.1]; exact ⟨by omega, h.root.2⟩
  · intro i h0 hi
    by_cases e : i = t.count
    · subst e; rw [new, hl]; simp only; rw [(same p hp).2.1]; exact ⟨hp, rfl, by omega⟩
    · have s := h.shape i h0 (by omega)
      rw [(same i (by omega)).1, (same i (by omega)).2.1, (same _ (by omega)).2.1, hl]
      exact s
  · intro i hi
    by_cases e : i = t.count
    · subst e; rw [new]; exact Nat.zero_le _
    · rw [(same i (by omega)).2.2.2.1, hl]; exact h.unread i (by omega)
  · intro i hi
    by_cases e : i = t.count
    · subst e; rw [new]; intro; rfl
    · rw [(same i (by omega)).2.2.2.1, (same i (by omega)).2.2.1]; exact h.empty i (by omega)
  · intro i h0 hi
    by_cases e : i = t.count
    · subst e; rw [new]; simp only; rw [(same p hp).2.2.1, opened]; intro c; cases c
    · have s := h.shape i h0 (by omega)
      rw [(same i (by omega)).1, (same i (by omega)).2.2.1, (same _ (by omega)).2.2.1]
      exact h.shut i h0 (by omega)
  · intro i h0 hi
    by_cases e : i = t.count
    · subst e; rw [new]; simp only; rw [(same p hp).2.2.1]; intro c; exact absurd c shut
    · have s := h.shape i h0 (by omega)
      rw [(same i (by omega)).1, (same i (by omega)).2.2.1, (same _ (by omega)).2.2.1]
      exact h.leaves i h0 (by omega)
  · intro i hi
    rw [sum _ fun _ _ => rfl]
    by_cases e : i = t.count
    · subst e; rw [new, none]; simp only; split <;> omega
    · rw [(same i (by omega)).2.2.2.2.2.2.2.2.2, h.live i (by omega)]; rfl
  · intro i hi
    rw [sum _ fun j hj => (same j hj).2.2.2.2.1]
    by_cases e : i = t.count
    · subst e; rw [new, none]; simp only; split <;> omega
    · rw [(same i (by omega)).2.2.2.2.2.2.2.2.1, h.held i (by omega), new]; rfl
  · intro i hi
    by_cases e : i = t.count
    · subst e; rw [new]; exact Nat.zero_le _
    · have s := same i (by omega)
      have := h.budget i (by omega)
      rw [s.2.2.2.2.2.1, s.2.2.2.2.1, s.2.2.2.2.2.2.2.2.1]
      split
      · next e => subst e; omega
      · exact this
  · intro i hi
    by_cases e : i = t.count
    · subst e; rw [new]; exact Nat.zero_le _
    · rw [(same i (by omega)).2.2.2.2.2.2.1, (same i (by omega)).2.2.2.2.2.2.2.1]
      exact h.routed i (by omega)

theorem good_spawn {t : Tree} (h : Good t) (caller : Caller) (p grant : Nat) :
    Good (spawn t caller p grant).1 := by
  unfold spawn refuse
  simp only
  repeat' split
  all_goals first
    | exact h
    | skip
  next inside _ ready deep funds _ _ =>
  have hp : p < t.count := by omega
  have money := h.budget p hp
  have opened : (t.node p).status.isOpen = true := by
    cases caller <;> simp [Tree.ready] at ready
    · exact (started_open ready).1
    · simp [ready, Status.isOpen]
  refine good_add h hp opened (by omega) (grant := grant) (by omega) rfl rfl ?_ ?_
  · simp [Tree.set]
  · intro j hj
    have : j ≠ t.count := by omega
    simp only [Tree.set, this, ite_false]
    by_cases e : j = p
    · subst e; simp
    · have : p ≠ j := fun c => e c.symm
      simp [e, this]

/-- An event that changes the money of one child `i` and its parent, which both stay open or, for
`gone`, closes the child. -/
theorem good_settle {t u : Tree} (h : Good t) {i : Nat} (h0 : 0 < i) (hi : i < t.count)
    (gone : Bool) (hc : u.count = t.count) (hl : u.limits = t.limits)
    (kin : ∀ j, (u.node j).parent = (t.node j).parent ∧ (u.node j).depth = (t.node j).depth ∧
      (u.node j).routed = (t.node j).routed ∧ (u.node j).revision = (t.node j).revision)
    (stay : ∀ j, j ≠ i → (u.node j).status = (t.node j).status ∧
      (u.node j).unread = (t.node j).unread ∧ (u.node j).grant = (t.node j).grant)
    (rest : ∀ j, j ≠ i → j ≠ (t.node i).parent → (u.node j).held = (t.node j).held ∧
      (u.node j).live = (t.node j).live ∧ (u.node j).spent = (t.node j).spent)
    (own : (u.node i).held = (t.node i).held ∧ (u.node i).live = (t.node i).live ∧
      (u.node i).spent = (t.node i).spent)
    (was : (t.node i).status ≠ .closed)
    (now : if gone then (u.node i).status = .closed ∧ (u.node i).unread = 0 ∧
        (t.node i).live = 0 ∧ (t.node i).status = .closing
      else (u.node i).status = (t.node i).status ∧ (u.node i).unread = (t.node i).unread)
    (paidHeld : (u.node (t.node i).parent).held + (t.node i).grant =
      (t.node (t.node i).parent).held + if gone then 0 else (u.node i).grant)
    (paidLive : (u.node (t.node i).parent).live + 1 =
      (t.node (t.node i).parent).live + if gone then 0 else 1)
    (money : (u.node i).spent + (u.node i).held ≤ (u.node i).grant)
    (paid : (u.node (t.node i).parent).spent + (u.node (t.node i).parent).held ≤
      (t.node (t.node i).parent).grant) : Good u := by
  have shape := h.shape i h0 hi
  have away : (t.node i).parent ≠ i := by omega
  have openEq : ∀ j, (u.node j).status.isOpen = (t.node j).status.isOpen := by
    intro j
    by_cases e : j = i
    · subst e; cases gone <;> simp at now <;> simp [now, Status.isOpen]
    · rw [(stay j e).1]
  -- The sums of every other parent stand, and `i`'s parent moves by its one changed child.
  have move : ∀ (x : Node → Nat), (∀ j, j ≠ i → x (u.node j) = x (t.node j)) → ∀ p,
      u.openSum x p + t.openChild x p i = t.openSum x p + u.openChild x p i := by
    intro x hx p
    refine openSum_change hc hi fun j _ hj => ?_
    simp only [Tree.openChild, (kin j).1, (stay j hj).1, hx j hj]
  have other : ∀ (x : Node → Nat) p, p ≠ (t.node i).parent →
      t.openChild x p i = 0 ∧ u.openChild x p i = 0 := by
    intro x p hp
    have : ¬ (t.node i).parent = p := fun e => hp e.symm
    simp [Tree.openChild, (kin i).1, this]
  have before : ∀ x : Node → Nat, t.openChild x (t.node i).parent i = x (t.node i) := by
    intro x; simp [Tree.openChild, was]; omega
  have after : ∀ x : Node → Nat, u.openChild x (t.node i).parent i =
      if gone then 0 else x (u.node i) := by
    intro x
    cases gone <;> simp at now <;> simp [Tree.openChild, (kin i).1, now, was]
    omega
  constructor
  · rw [hc, (kin 0).2.1]; exact h.root
  · intro j j0 hj
    rw [hc] at hj
    rw [(kin j).1, (kin j).2.1, (kin _).2.1, hl]; exact h.shape j j0 hj
  · intro j hj
    rw [hc] at hj; rw [hl]
    by_cases e : j = i
    · subst e
      have := h.unread j hj
      cases gone <;> simp at now <;> omega
    · rw [(stay j e).2.1]; exact h.unread j hj
  · intro j hj
    rw [hc] at hj
    by_cases e : j = i
    · subst e; intro s
      cases gone <;> simp at now
      · exact absurd (now.1 ▸ s) was
      · exact now.2.1
    · rw [(stay j e).2.1, (stay j e).1]; exact h.empty j hj
  · intro j j0 hj
    rw [hc] at hj
    rw [(kin j).1, openEq, openEq]; exact h.shut j j0 hj
  · intro j j0 hj s
    rw [hc] at hj; rw [(kin j).1] at s
    by_cases p : (t.node j).parent = i
    · -- A closed `i` has no child that is not closed.
      cases gone <;> simp at now
      · rw [p, now.1] at s; exact absurd s was
      · have none := h.live i hi
        rw [now.2.2.1] at none
        have ji : j ≠ i := by have := h.shape j j0 hj; omega
        rw [(stay j ji).1]
        apply Classical.byContradiction
        intro c
        have := term_le_sumTo (f := t.openChild (fun _ => 1) i) hj
        have one : t.openChild (fun _ => 1) i j = 1 := by simp [Tree.openChild, p, c]; omega
        rw [one] at this
        simp only [Tree.openSum] at none
        omega
    · rw [(stay _ p).1] at s
      have old := h.leaves j j0 hj s
      by_cases e : j = i
      · subst e; exact absurd old was
      · rw [(stay j e).1]; exact old
  · intro j hj
    rw [hc] at hj
    have m := move (fun _ => 1) (fun _ _ => rfl) j
    have old := h.live j hj
    by_cases p : j = (t.node i).parent
    · subst p; rw [before, after] at m; omega
    · have o := other (fun _ => 1) j p
      have : (u.node j).live = (t.node j).live := by
        by_cases e : j = i
        · subst e; exact own.2.1
        · exact (rest j e p).2.1
      omega
  · intro j hj
    rw [hc] at hj
    have m := move Node.grant (fun j e => (stay j e).2.2) j
    have old := h.held j hj
    by_cases p : j = (t.node i).parent
    · subst p; rw [before, after] at m; omega
    · have o := other Node.grant j p
      have : (u.node j).held = (t.node j).held := by
        by_cases e : j = i
        · subst e; exact own.1
        · exact (rest j e p).1
      omega
  · intro j hj
    rw [hc] at hj
    by_cases e : j = i
    · subst e; exact money
    · rw [(stay j e).2.2]
      by_cases p : j = (t.node i).parent
      · subst p; exact paid
      · rw [(rest j e p).1, (rest j e p).2.2]; exact h.budget j hj
  · intro j hj
    rw [hc] at hj
    rw [(kin j).2.2.1, (kin j).2.2.2]; exact h.routed j hj

/-- The parent holds at least the grant of a child that is not closed. -/
theorem held_covers {t : Tree} (h : Good t) {i : Nat} (h0 : 0 < i) (hi : i < t.count)
    (o : (t.node i).status ≠ .closed) :
    (t.node i).grant ≤ (t.node (t.node i).parent).held ∧
      1 ≤ (t.node (t.node i).parent).live := by
  have shape := h.shape i h0 hi
  have a := h.held (t.node i).parent (by omega)
  have b := h.live (t.node i).parent (by omega)
  have x := term_le_sumTo (f := t.openChild Node.grant (t.node i).parent) hi
  have y := term_le_sumTo (f := t.openChild (fun _ => 1) (t.node i).parent) hi
  have z : i ≠ 0 := by omega
  simp only [Tree.openSum] at a b
  simp only [Tree.openChild, z, o, ne_eq, not_false_eq_true, and_self, ite_true] at x y
  omega

/-- The root's grant has no parent to come out of. -/
theorem good_root {t : Tree} (h : Good t) (grant : Nat)
    (room : (t.node 0).spent + (t.node 0).held ≤ grant) :
    Good (t.set 0 { t.node 0 with grant }) := by
  have sum : ∀ (x : Node → Nat) p, Tree.openSum (t.set 0 { t.node 0 with grant }) x p =
      t.openSum x p := by
    intro x p
    refine sumTo_congr fun j _ => ?_
    by_cases e : j = 0 <;> simp [Tree.openChild, Tree.set, e]
  have at0 : ∀ j, j ≠ 0 → (t.set 0 { t.node 0 with grant }).node j = t.node j := by
    intro j e; simp [Tree.set, e]
  have kin : ∀ (β : Type) (f : Node → β), (∀ n g, f { n with grant := g } = f n) → ∀ j,
      f ((t.set 0 { t.node 0 with grant }).node j) = f (t.node j) := by
    intro β f hf j
    by_cases e : j = 0
    · subst e; simp [Tree.set, hf]
    · rw [at0 j e]
  have P := kin _ Node.parent fun _ _ => rfl
  have D := kin _ Node.depth fun _ _ => rfl
  have S := kin _ Node.status fun _ _ => rfl
  constructor
  · exact ⟨h.root.1, by rw [D]; exact h.root.2⟩
  · intro i h0 hi; rw [P, D, D]; exact h.shape i h0 hi
  · intro i hi; rw [kin _ Node.unread fun _ _ => rfl]; exact h.unread i hi
  · intro i hi; rw [kin _ Node.unread fun _ _ => rfl, S]; exact h.empty i hi
  · intro i h0 hi; rw [P, S, S]; exact h.shut i h0 hi
  · intro i h0 hi; rw [P, S, S]; exact h.leaves i h0 hi
  · intro i hi; rw [sum, kin _ Node.live fun _ _ => rfl]; exact h.live i hi
  · intro i hi; rw [sum, kin _ Node.held fun _ _ => rfl]; exact h.held i hi
  · intro i hi
    by_cases e : i = 0
    · subst e; simpa [Tree.set] using room
    · rw [at0 i e]; exact h.budget i hi
  · intro i hi
    rw [kin _ Node.routed fun _ _ => rfl, kin _ Node.revision fun _ _ => rfl]
    exact h.routed i hi

theorem good_budget {t : Tree} (h : Good t) (caller : Caller) (id grant : Nat) :
    Good (setBudget t caller id grant).1 := by
  unfold setBudget refuse
  simp only
  repeat' split
  all_goals first
    | exact h
    | skip
  · next inside _ opened low root =>
    subst root
    have z := h.root.1
    exact good_root h grant (by omega)
  · next inside _ opened low root room =>
    have hi : id < t.count := by omega
    have shape := h.shape id (by omega) hi
    have o : (t.node id).status ≠ .closed := by intro e; rw [e] at opened; simp [Status.isOpen] at opened
    have cover := held_covers h (by omega) hi o
    have away : (t.node id).parent ≠ id := by omega
    have up := h.budget _ (show (t.node id).parent < t.count by omega)
    refine good_settle (i := id) h (by omega) hi false rfl rfl ?_ ?_ ?_ ?_ o ?_ ?_ ?_ ?_ ?_
    · intro j; simp only [Tree.set]; split
      · next e => subst e; simp
      · split
        · next e => subst e; simp
        · simp
    · intro j e; simp only [Tree.set, e, ite_false]; split
      · next e => subst e; simp
      · simp
    · intro j e p; simp [Tree.set, e, p]
    · simp [Tree.set]
    · simp [Tree.set]
    · simp [Tree.set, away]; omega
    · simp [Tree.set, away]
    · simp [Tree.set]; omega
    · simp [Tree.set, away]; omega

theorem good_stopped {t : Tree} (h : Good t) (id : Nat) : Good (stopped t id).1 := by
  unfold stopped refuse
  simp only
  repeat' split
  all_goals first
    | exact h
    | skip
  · next inside busy root =>
    subst root
    have z := h.root.1
    have closing : (t.node 0).status = .closing ∧ (t.node 0).live = 0 := by
      constructor <;> apply Classical.byContradiction <;> intro c <;> exact busy (by simp [c])
    have sum : ∀ (x : Node → Nat) p, Tree.openSum
        (t.set 0 { t.node 0 with status := .closed, unread := 0 }) x p = t.openSum x p := by
      intro x p
      refine sumTo_congr fun j _ => ?_
      by_cases e : j = 0 <;> simp [Tree.openChild, Tree.set, e]
    have shut := h.live 0 z
    rw [closing.2] at shut
    constructor
    · exact ⟨z, by simpa [Tree.set] using h.root.2⟩
    · intro i h0 hi
      have s := h.shape i h0 hi
      have e : i ≠ 0 := by omega
      simp only [Tree.set, e, ite_false]
      split
      · next p => rw [p] at s ⊢; exact s
      · exact s
    · intro i hi
      simp only [Tree.set]; split
      · exact Nat.zero_le _
      · exact h.unread i hi
    · intro i hi
      simp only [Tree.set]; split
      · intro; rfl
      · exact h.empty i hi
    · intro i h0 hi
      have k := h.shut i h0 hi
      have e : i ≠ 0 := by omega
      simp only [Tree.set, e, ite_false]
      split
      · next p => rw [p, closing.1] at k; intro; exact k rfl
      · exact k
    · intro i h0 hi
      have k := h.leaves i h0 hi
      have e : i ≠ 0 := by omega
      simp only [Tree.set, e, ite_false]
      split
      · next p =>
        intro _
        apply Classical.byContradiction
        intro c
        have := term_le_sumTo (f := t.openChild (fun _ => 1) 0) (n := t.count) hi
        have one : t.openChild (fun _ => 1) 0 i = 1 := by simp [Tree.openChild, p, c]; omega
        rw [one] at this
        simp only [Tree.openSum] at shut
        omega
      · exact k
    · intro i hi
      rw [sum, ← h.live i hi]
      simp only [Tree.set]; split
      · next e => subst e; rfl
      · rfl
    · intro i hi
      rw [sum, ← h.held i hi]
      simp only [Tree.set]; split
      · next e => subst e; rfl
      · rfl
    · intro i hi
      have := h.budget i hi
      simp only [Tree.set]; split
      · next e => subst e; exact this
      · exact this
    · intro i hi
      have := h.routed i hi
      simp only [Tree.set]; split
      · next e => subst e; exact this
      · exact this
  · next inside busy root =>
    have hi : id < t.count := by omega
    have closing : (t.node id).status = .closing ∧ (t.node id).live = 0 := by
      constructor <;> apply Classical.byContradiction <;> intro c <;> exact busy (by simp [c])
    have shape := h.shape id (by omega) hi
    have o : (t.node id).status ≠ .closed := by rw [closing.1]; intro c; cases c
    have cover := held_covers h (by omega) hi o
    have away : (t.node id).parent ≠ id := by omega
    have back : id ≠ (t.node id).parent := by omega
    have up := h.budget _ (show (t.node id).parent < t.count by omega)
    have own := h.budget id hi
    refine good_settle (i := id) h (by omega) hi true rfl rfl ?_ ?_ ?_ ?_ o ?_ ?_ ?_ ?_ ?_
    · intro j; simp only [Tree.set]; split
      · next e => subst e; simp
      · split
        · next e => subst e; simp
        · simp
    · intro j e; simp only [Tree.set, e, ite_false]; split
      · next e => subst e; simp
      · simp
    · intro j e p; simp [Tree.set, e, p]
    · simp [Tree.set, back]
    · simp [Tree.set, back, closing]
    · simp [Tree.set]; omega
    · simp [Tree.set]; omega
    · simp [Tree.set, back]; omega
    · simp [Tree.set]; omega

/-- Every event keeps the laws. -/
theorem good_step {t : Tree} (h : Good t) (e : Event) : Good (step t e).1 := by
  cases e with
  | spawn caller parent grant => exact good_spawn h caller parent grant
  | message sender target => exact good_message h sender target
  | budget caller id grant => exact good_budget h caller id grant
  | close caller id => exact good_close h caller id
  | stopped id => exact good_stopped h id
  | start id =>
    simp only [step, refuse]
    split
    · exact h
    · split
      · exact h
      · next inside p =>
        have p : (t.node id).status = .pending := by
          apply Classical.byContradiction; intro c; exact p c
        exact good_open h (by omega) ⟨rfl, rfl, rfl, rfl, rfl⟩ (by rw [p]; rfl) rfl
          (h.unread id (by omega)) (h.budget id (by omega)) (h.routed id (by omega))
  | read id pending =>
    simp only [step, refuse]
    split
    · exact h
    · split
      · exact h
      · split
        · exact h
        · next c =>
          have s : (t.node id).status.started = true := by
            apply Classical.byContradiction; intro n; exact c (Or.inl (by simpa using n))
          have m := h.unread id (by omega)
          exact good_open h (by omega) ⟨rfl, rfl, rfl, rfl, rfl⟩ (started_open s).1 rfl
            (by simp only; omega) (h.budget id (by omega)) (h.routed id (by omega))
  | finish id outcome =>
    simp only [step, refuse]
    split
    · exact h
    · split
      · exact h
      · next inside r =>
        have r : (t.node id).status = .running := by
          apply Classical.byContradiction; intro c; exact r c
        have := h.routed id (by omega)
        exact good_open h (by omega) ⟨rfl, rfl, rfl, rfl, rfl⟩ (by rw [r]; rfl)
          (by cases outcome <;> rfl) (h.unread id (by omega)) (h.budget id (by omega))
          (by simp only; omega)
  | deliver id known =>
    simp only [step, refuse]
    repeat' split
    all_goals exact h
  | routed id revision =>
    simp only [step, refuse]
    split
    · exact h
    · have := h.routed id (by omega)
      exact good_set h (by omega) ⟨rfl, rfl, rfl, rfl, rfl⟩ Iff.rfl rfl
        ⟨h.unread id (by omega), h.empty id (by omega)⟩ (h.budget id (by omega))
        (by simp only; omega)
  | recover id =>
    simp only [step, refuse]
    repeat' split
    all_goals exact h
  | spend id units =>
    simp only [step, refuse]
    split
    · exact h
    · split
      · exact h
      · split
        · exact h
        · next inside r room =>
          have r : (t.node id).status = .running := by
            apply Classical.byContradiction; intro c; exact r c
          have := h.budget id (by omega)
          exact good_open h (by omega) ⟨rfl, rfl, rfl, rfl, rfl⟩ (by rw [r]; rfl)
            (by simp only [r]; rfl) (h.unread id (by omega)) (by simp only; omega)
            (h.routed id (by omega))
  | interrupt caller id =>
    simp only [step, refuse]
    repeat' split
    all_goals exact h
  | stop_next =>
    simp only [step]
    split <;> exact h

theorem good_run {t : Tree} (h : Good t) (es : List Event) : Good (run t es) := by
  induction es generalizing t with
  | nil => exact h
  | cons e es ih => exact ih (good_step h e)

/-! ## E1: the shape -/

/-- E1: ids only grow, and a node keeps its parent and its depth for good. -/
theorem step_keeps_shape {t : Tree} (e : Event) :
    t.count ≤ (step t e).1.count ∧ ∀ i, i < t.count →
      ((step t e).1.node i).parent = (t.node i).parent ∧
        ((step t e).1.node i).depth = (t.node i).depth := by
  cases e <;> simp only [step, spawn, message, setBudget, close, stopped, refuse, Tree.mark]
  case spawn caller p grant =>
    (repeat' split) <;> refine ⟨by simp, ?_⟩ <;> intro i hi <;> simp only [Tree.set] <;> try simp
    have : i ≠ t.count := by omega
    simp only [this, ite_false]
    split
    · next e => subst e; exact ⟨rfl, rfl⟩
    · exact ⟨rfl, rfl⟩
  all_goals
    (repeat' split) <;> refine ⟨by simp [Tree.set], ?_⟩ <;> intro i hi <;> simp only [Tree.set]
    all_goals (repeat' split) <;> simp_all

theorem run_keeps_shape (es : List Event) {t : Tree} :
    t.count ≤ (run t es).count ∧ ∀ i, i < t.count →
      ((run t es).node i).parent = (t.node i).parent ∧
        ((run t es).node i).depth = (t.node i).depth := by
  induction es generalizing t with
  | nil => exact ⟨Nat.le_refl _, fun _ _ => ⟨rfl, rfl⟩⟩
  | cons e es ih =>
    have one := step_keeps_shape (t := t) e
    have rest := ih (t := (step t e).1)
    refine ⟨Nat.le_trans one.1 rest.1, fun i hi => ?_⟩
    have a := one.2 i hi
    have b := rest.2 i (by omega)
    exact ⟨b.1.trans a.1, b.2.trans a.2⟩

/-- E1: a spawn hands out an id that no node ever had, within the depth and the width. -/
theorem created_is_fresh {t : Tree} {e : Event} {id : Nat} (c : (step t e).2 = .created id) :
    id = t.count ∧ (step t e).1.count = t.count + 1 ∧ t.count < t.limits.slots ∧
      ((step t e).1.node id).depth ≤ t.limits.depth ∧
        t.resident ((step t e).1.node id).depth < t.limits.width := by
  revert c
  cases e <;> simp only [step, spawn, message, setBudget, close, stopped, refuse] <;>
    (repeat' split) <;> simp_all
  intro e; subst e
  simp [Tree.set]; omega

/-- A refused event changes nothing. -/
theorem refused_changes_nothing {t : Tree} {e : Event} {why : Refusal}
    (r : (step t e).2 = .refused why) : (step t e).1 = t := by
  revert r
  cases e <;> simp only [step, spawn, message, setBudget, close, stopped, refuse] <;>
    (repeat' split) <;> simp_all

/-! ## E2: mail -/

theorem foldl_min (rest : List Nat) (first : Nat) :
    (rest.foldl min first = first ∨ rest.foldl min first ∈ rest) ∧
      rest.foldl min first ≤ first ∧ ∀ x ∈ rest, rest.foldl min first ≤ x := by
  induction rest generalizing first with
  | nil => simp
  | cons a rest ih =>
    have ⟨x, y, z⟩ := ih (min first a)
    simp only [List.foldl_cons, List.mem_cons]
    refine ⟨?_, by omega, ?_⟩
    · rcases x with x | x
      · rw [x]; omega
      · exact Or.inr (Or.inr x)
    · intro b hb
      rcases hb with rfl | hb
      · omega
      · exact z b hb

/-- E2: a read takes a pending message that no other pending message is older than. -/
theorem read_takes_oldest {t : Tree} {id seq : Nat} {pending : List Nat}
    (r : (step t (.read id pending)).2 = .take seq) :
    seq ∈ pending ∧ ∀ x ∈ pending, seq ≤ x := by
  revert r
  simp only [step, refuse]
  split
  · simp
  · split
    · simp
    · next first rest =>
      split
      · simp
      · intro e; injection e with e; subst e
        have ⟨a, b, c⟩ := foldl_min rest first
        refine ⟨by simpa using a, ?_⟩
        intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · exact b
        · exact c x hx

/-- E2, E4: an admitted message goes to another node that has started, is open, and has room. -/
theorem admitted_is_ready {t : Tree} {sender : Caller} {target : Nat}
    (a : (step t (.message sender target)).2 = .admit) :
    target < t.count ∧ sender ≠ .agent target ∧ (t.node target).status.started = true ∧
      (t.node target).unread < t.limits.unread := by
  have go : ∀ s : Status, s.isOpen = true → s ≠ .pending → s.started = true := by
    intro s; cases s <;> simp [Status.isOpen, Status.started]
  revert a
  simp only [step, message, refuse]
  cases sender <;> simp only <;> (repeat' split) <;> simp_all <;> omega

/-! ## E3: completions -/

/-- E3: a node that owes a completion is asked for it again after every restore. -/
theorem owed_is_routed {t : Tree} {id : Nat} (hi : id < t.count) (h0 : id ≠ 0)
    (owes : (t.node id).routed < (t.node id).revision) :
    (step t (.recover id)).2 = .route (t.node id).revision := by
  simp only [step, refuse]
  rw [ite_eq_right (by omega), ite_eq_right (by omega)]

/-- The host with its parents' journals, which hold the keys of the completions they admitted. -/
structure Mail where
  tree : Tree
  keys : List (Nat × Nat) := []

inductive Post where
  /-- Any event but a delivery and a confirmation. -/
  | event (e : Event)
  /-- The host looks the key up, and stores it with the message it admits. -/
  | deliver (id : Nat)
  /-- The host confirms a revision that the parent's journal holds, now or much later. -/
  | confirm (id revision : Nat)
  /-- A crash: the restored tree has forgotten which revisions of a node it confirmed. -/
  | crash (id : Nat)

def Mail.step (m : Mail) : Post → Mail
  | .event (.routed _ _) => m
  | .event e => { m with tree := (_root_.step m.tree e).1 }
  | .deliver id =>
    let key := (id, (m.tree.node id).revision)
    match (_root_.step m.tree (.deliver id (m.keys.contains key))).2 with
    | .admit => { m with keys := key :: m.keys }
    | _ => m
  | .confirm id revision =>
    if (id, revision) ∈ m.keys then
      { m with tree := (_root_.step m.tree (.routed id revision)).1 }
    else m
  | .crash id => { m with tree := m.tree.set id { m.tree.node id with routed := 0 } }

/-- What the routes keep: a key names a finished revision, no key repeats, and a confirmed
revision is one that the parent holds. -/
structure Kept (m : Mail) : Prop where
  known : ∀ k ∈ m.keys, k.1 < m.tree.count ∧ k.2 ≤ (m.tree.node k.1).revision
  once : m.keys.Nodup
  held : ∀ i, i < m.tree.count → (m.tree.node i).routed = 0 ∨
    (i, (m.tree.node i).routed) ∈ m.keys

theorem step_keeps_revision {t : Tree} (e : Event) {i : Nat} (hi : i < t.count) :
    (t.node i).revision ≤ ((step t e).1.node i).revision ∧
      ((∀ id r, e ≠ .routed id r) → ((step t e).1.node i).routed = (t.node i).routed) := by
  have ne : i ≠ t.count := by omega
  cases e <;> simp only [step, spawn, message, setBudget, close, stopped, refuse, Tree.mark] <;>
    (repeat' split) <;> simp only [Tree.set, ne, ite_false] <;> (repeat' split) <;>
    simp_all <;> omega

theorem kept_step {m : Mail} (h : Kept m) (p : Post) : Kept (m.step p) := by
  cases p with
  | event e =>
    have go : (∀ id r, e ≠ .routed id r) →
        Kept { m with tree := (_root_.step m.tree e).1 } := by
      intro other
      have shape := step_keeps_shape (t := m.tree) e
      refine ⟨fun k hk => ?_, h.once, fun i hi => ?_⟩
      · have := h.known k hk
        have := (step_keeps_revision e this.1).1
        simp only; omega
      · by_cases old : i < m.tree.count
        · simp only [(step_keeps_revision e old).2 other]; exact h.held i old
        · left
          have : (_root_.step m.tree e).1.count ≤ m.tree.count ∨
              ((_root_.step m.tree e).1.node m.tree.count).routed = 0 ∧
                (_root_.step m.tree e).1.count = m.tree.count + 1 := by
            cases e <;> simp only [step, spawn, message, setBudget, close, stopped, refuse,
              Tree.mark, Tree.set] <;> (repeat' split) <;> simp_all
          simp only at hi ⊢
          rcases this with c | c
          · omega
          · have : i = m.tree.count := by omega
            rw [this]; exact c.1
    cases e <;> first
      | exact h
      | exact go (by intro _ _ c; cases c)
  | deliver id =>
    simp only [Mail.step]
    split
    · next admits =>
      have fresh : (id, (m.tree.node id).revision) ∉ m.keys ∧ id < m.tree.count := by
        constructor
        · intro known
          have k : m.keys.contains (id, (m.tree.node id).revision) = true := by simpa using known
          revert admits
          rw [k]
          simp only [step, refuse]
          repeat' split
          all_goals simp_all
        · revert admits
          simp only [step, refuse]
          split
          · intro c; cases c
          · intro; omega
      refine ⟨fun k hk => ?_, List.nodup_cons.2 ⟨fresh.1, h.once⟩, fun i hi => ?_⟩
      · rcases List.mem_cons.1 hk with rfl | old
        · exact ⟨fresh.2, Nat.le_refl _⟩
        · exact h.known k old
      · exact (h.held i hi).imp (fun z => z) fun c => List.mem_cons_of_mem _ c
    · exact h
  | confirm id revision =>
    simp only [Mail.step]
    split
    · next key =>
      have known := h.known _ key
      simp only at known
      simp only [step, refuse]
      rw [ite_eq_right (by omega)]
      refine ⟨fun k hk => ?_, h.once, fun i hi => ?_⟩
      · have := h.known k hk
        simp only [Tree.set]
        split
        · next e => rw [e] at this ⊢; exact this
        · exact this
      · simp only [Tree.set] at hi ⊢
        split
        · next e =>
          subst e
          by_cases older : revision ≤ (m.tree.node i).routed
          · rw [show max (m.tree.node i).routed (min revision (m.tree.node i).revision) =
              (m.tree.node i).routed by omega]
            exact h.held i hi
          · right
            rw [show max (m.tree.node i).routed (min revision (m.tree.node i).revision) =
              revision by omega]
            exact key
        · exact h.held i hi
    · exact h
  | crash id =>
    refine ⟨fun k hk => ?_, h.once, fun i hi => ?_⟩
    · have := h.known k hk
      simp only [Mail.step, Tree.set]
      split
      · next e => rw [e] at this ⊢; exact this
      · exact this
    · simp only [Mail.step, Tree.set]
      split
      · exact Or.inl rfl
      · exact h.held i hi

/-- E3 for every order of finishes, deliveries, late confirmations and crashes: a parent admits
each revision at most once, and a tree that owes a node nothing has a parent that holds the node's
last revision. A node that is owed one is routed again (`owed_is_routed`). -/
theorem completions_arrive_once {t : Tree} (fresh : ∀ i, i < t.count → (t.node i).routed = 0)
    (ps : List Post) :
    let m := ps.foldl Mail.step { tree := t }
    m.keys.Nodup ∧ ∀ i, i < m.tree.count → 0 < (m.tree.node i).revision →
      (m.tree.node i).revision ≤ (m.tree.node i).routed →
        (i, (m.tree.node i).routed) ∈ m.keys := by
  have go : ∀ (ps : List Post) (m : Mail), Kept m → Kept (ps.foldl Mail.step m) := by
    intro ps
    induction ps with
    | nil => intro m h; exact h
    | cons p ps ih => intro m h; exact ih _ (kept_step h p)
  have h := go ps { tree := t } ⟨by simp, List.nodup_nil, fun i hi => Or.inl (fresh i hi)⟩
  refine ⟨h.once, fun i hi some all => ?_⟩
  rcases h.held i hi with z | k
  · omega
  · exact k

/-! ## E4 and E5: closing -/

/-- E4: an agent's close leaves the agent and all of its ancestors as they were. No policy lets an
agent stop the line above it. -/
theorem close_spares_line {t : Tree} (h : Good t) {c id : Nat}
    (ok : (step t (.close (.agent c) id)).2 = .close) {j : Nat} (up : t.over j c) :
    (step t (.close (.agent c) id)).1.node j = t.node j := by
  revert ok
  simp only [step, close, refuse]
  repeat' split
  all_goals first
    | (intro ok; cases ok; done)
    | skip
  next inside _ allowed _ _ =>
  intro _
  have allowed : t.allows .close (.agent c) id = true := by simpa using allowed
  have below := allowed_is_below h allowed
  have hc : c < t.count := by
    simp only [Tree.allows] at allowed
    split at allowed
    · cases allowed
    · omega
  simp only [Tree.mark]
  split
  · next marked =>
    exfalso; apply below
    rcases marked.2.2 with e | e
    · subst e; exact up
    · obtain ⟨k, hk, a⟩ := isAncestor_iff.1 e
      obtain ⟨l, hl, b⟩ := up
      have d := above_depth h hc l hl
      subst b
      exact ⟨l + (k + 1), by omega, by rw [← above_add]; exact a⟩
  · rfl

/-- E5: a host is asked to stop only a closing node, and only once its children have closed. -/
theorem stop_is_leaf {t : Tree} (h : Good t) {id : Nat} (s : (step t .stop_next).2 = .stop id) :
    id < t.count ∧ (t.node id).status = .closing ∧
      ∀ i, 0 < i → i < t.count → (t.node i).parent = id → (t.node i).status = .closed := by
  simp only [step] at s
  split at s
  · next i found =>
    injection s with e; subst e
    have inside := List.mem_range.1 (List.mem_of_find?_eq_some found)
    have sat := List.find?_some found
    simp only [decide_eq_true_eq] at sat
    refine ⟨inside, sat.1, ?_⟩
    intro j h0 hj p
    apply Classical.byContradiction
    intro c
    have l := h.live _ inside
    rw [sat.2] at l
    have := term_le_sumTo (f := t.openChild (fun _ => 1) i) hj
    have one : t.openChild (fun _ => 1) i j = 1 := by simp [Tree.openChild, p, c]; omega
    rw [one] at this
    simp only [Tree.openSum] at l
    omega
  · cases s

theorem sumTo_zero {f : Nat → Nat} {n : Nat} (h : ∀ i, i < n → f i = 0) : sumTo f n = 0 := by
  induction n with
  | zero => rfl
  | succ n ih => simp [sumTo, ih fun i hi => h i (by omega), h n (by omega)]

/-- The greatest number below `n` with a property. -/
theorem greatest {P : Nat → Prop} : ∀ n, (∃ i, i < n ∧ P i) →
    ∃ i, i < n ∧ P i ∧ ∀ j, i < j → j < n → ¬ P j := by
  intro n
  induction n with
  | zero => rintro ⟨i, hi, _⟩; omega
  | succ n ih =>
    rintro ⟨i, hi, p⟩
    by_cases last : P n
    · exact ⟨n, by omega, last, by intro j; omega⟩
    · have : i ≠ n := by intro e; subst e; exact last p
      obtain ⟨m, hm, pm, above⟩ := ih ⟨i, by omega, p⟩
      refine ⟨m, by omega, pm, ?_⟩
      intro j hj hn
      by_cases e : j = n
      · subst e; exact last
      · exact above j hj (by omega)

/-- E5: while a node is closing, some node can stop, so a close never gets stuck. -/
theorem closing_moves {t : Tree} (h : Good t) {i : Nat} (hi : i < t.count)
    (closing : (t.node i).status = .closing) : ∃ id, (step t .stop_next).2 = .stop id := by
  obtain ⟨m, hm, pm, above⟩ := greatest (P := fun i => (t.node i).status = .closing) t.count
    ⟨i, hi, closing⟩
  have leaf : (t.node m).live = 0 := by
    rw [h.live m hm]
    refine sumTo_zero fun j hj => ?_
    simp only [Tree.openChild]
    split
    · next c =>
      have s := h.shape j (by omega) hj
      have shut := h.shut j (by omega) hj (by rw [c.2.1, pm]; rfl)
      rcases isOpen_mono.1 shut with e | e
      · exact absurd e (above j (by omega) hj)
      · exact absurd e c.2.2
    · rfl
  simp only [step]
  split
  · exact ⟨_, rfl⟩
  · next none =>
    have := List.find?_eq_none.1 none m (List.mem_range.2 hm)
    simp [pm, leaf] at this

/-- The nodes that a close has not ended. -/
def Tree.left (t : Tree) : Nat := sumTo (fun i => if (t.node i).status = .closed then 0 else 1) t.count

/-- E5: each stop that a host is asked for ends one node, so a close takes at most as many stops
as there are nodes. -/
theorem stop_ends_one {t : Tree} (h : Good t) {id : Nat} (s : (step t .stop_next).2 = .stop id) :
    (step t (.stopped id)).1.left + 1 = t.left := by
  have ⟨hi, closing, _⟩ := stop_is_leaf h s
  have live : (t.node id).live = 0 := by
    simp only [step] at s
    split at s
    · next i found =>
      injection s with e; subst e
      have sat := List.find?_some found
      simp only [decide_eq_true_eq] at sat
      exact sat.2
    · cases s
  have change : ∀ u : Tree, u.count = t.count → (u.node id).status = .closed →
      (∀ j, j ≠ id → (u.node j).status = (t.node j).status) → u.left + 1 = t.left := by
    intro u hc now rest
    have := sumTo_change (f := fun i => if (t.node i).status = .closed then 0 else 1)
      (g := fun i => if (u.node i).status = .closed then 0 else 1) hi
      (fun j _ e => by simp only [rest j e])
    simp only [now, closing, reduceCtorEq, ite_false, ite_true] at this
    simp only [Tree.left, hc]; omega
  simp only [step, stopped, refuse]
  rw [ite_eq_right (by omega), ite_eq_right (by simp [closing, live])]
  split
  · next e =>
    refine change _ rfl ?_ ?_
    · simp [Tree.set]
    · intro j ne; simp [Tree.set, ne]
  · next e =>
    have shape := h.shape id (by omega) hi
    have back : id ≠ (t.node id).parent := by omega
    refine change _ rfl ?_ ?_
    · simp [Tree.set, back]
    · intro j ne; simp only [Tree.set, ne, ite_false]; split
      · next e => subst e; simp
      · rfl

/-! ## E6: budgets of whole subtrees -/

/-- What a node and the nodes below it that are not closed have spent, `fuel` levels down. -/
def Tree.subtree (t : Tree) : Nat → Nat → Nat
  | 0, v => (t.node v).spent
  | fuel + 1, v => (t.node v).spent + sumTo
      (fun i => if i ≠ 0 ∧ (t.node i).parent = v ∧ (t.node i).status ≠ .closed
        then t.subtree fuel i else 0) t.count

/-- E6: a whole subtree, however deep, spends within the grant of its top node. -/
theorem subtree_within_grant {t : Tree} (h : Good t) : ∀ fuel v, v < t.count →
    t.subtree fuel v ≤ (t.node v).grant := by
  intro fuel
  induction fuel with
  | zero => intro v hv; have := h.budget v hv; simp only [Tree.subtree]; omega
  | succ fuel ih =>
    intro v hv
    have b := h.budget v hv
    have e := h.held v hv
    have := sumTo_le (n := t.count) (f := fun i =>
        if i ≠ 0 ∧ (t.node i).parent = v ∧ (t.node i).status ≠ .closed
        then t.subtree fuel i else 0) (g := t.openChild Node.grant v) (by
      intro i hi
      simp only [Tree.openChild]
      split
      · exact ih i hi
      · exact Nat.le_refl _)
    simp only [Tree.openSum] at e
    simp only [Tree.subtree]; omega

theorem sumTo_swap (f : Nat → Nat → Nat) (m : Nat) : ∀ n,
    sumTo (fun p => sumTo (f p) m) n = sumTo (fun i => sumTo (fun p => f p i) n) m := by
  intro n
  induction n with
  | zero => simp only [sumTo]; exact (sumTo_zero fun _ _ => rfl).symm
  | succ n ih => simp only [sumTo, ih, sumTo_add]

theorem sumTo_one {f : Nat → Nat} {n p : Nat} (hp : p < n) (h : ∀ i, i < n → i ≠ p → f i = 0) :
    sumTo f n = f p := by
  have := sumTo_change (f := fun _ => 0) (g := f) hp fun j hj e => h j hj e
  rw [sumTo_zero (f := fun _ => 0) fun _ _ => rfl] at this
  omega

/-- `x` of the root and of each node that is not closed. A closed node's spending is its
parent's. -/
def Tree.counted (t : Tree) (x : Node → Nat) (i : Nat) : Nat :=
  if i = 0 ∨ (t.node i).status ≠ .closed then x (t.node i) else 0

/-- Every unit that a run spent. -/
def Tree.consumed (t : Tree) : Nat := sumTo (t.counted Node.spent) t.count

/-- E6: all that the agents of a tree ever spent, the closed ones too, is within the root's
grant. -/
theorem consumed_within_grant {t : Tree} (h : Good t) : t.consumed ≤ (t.node 0).grant := by
  -- What the counted nodes hold is what the counted nodes but the root were granted.
  have held : sumTo (t.counted Node.held) t.count =
      sumTo (fun i => if i = 0 then 0 else t.counted Node.grant i) t.count := by
    have a : sumTo (t.counted Node.held) t.count =
        sumTo (fun p => sumTo (t.openChild Node.grant p) t.count) t.count := by
      refine sumTo_congr fun p hp => ?_
      have e := h.held p hp
      simp only [Tree.counted]
      split
      · exact e
      · next c =>
        have c : p ≠ 0 ∧ (t.node p).status = .closed := by
          refine ⟨fun e => c (Or.inl e), Classical.byContradiction fun n => c (Or.inr n)⟩
        refine (sumTo_zero fun i hi => ?_).symm
        simp only [Tree.openChild]
        split
        · next o => exact absurd (h.leaves i (by omega) hi (by rw [o.2.1]; exact c.2)) o.2.2
        · rfl
    rw [a, sumTo_swap]
    refine sumTo_congr fun i hi => ?_
    by_cases z : i = 0
    · subst z; simp only [ite_true]
      exact sumTo_zero fun p _ => by simp [Tree.openChild]
    · have s := h.shape i (by omega) hi
      rw [sumTo_one (p := (t.node i).parent) (by omega) fun p _ e => by
        have : ¬ (t.node i).parent = p := fun c => e c.symm
        simp [Tree.openChild, this]]
      simp [Tree.openChild, Tree.counted, z]
  have grants : sumTo (t.counted Node.grant) t.count =
      sumTo (fun i => if i = 0 then 0 else t.counted Node.grant i) t.count + (t.node 0).grant := by
    have := sumTo_change (f := fun i => if i = 0 then 0 else t.counted Node.grant i)
      (g := t.counted Node.grant) h.root.1 fun j _ e => by simp [e]
    simp only [ite_true] at this
    have z : t.counted Node.grant 0 = (t.node 0).grant := by simp [Tree.counted]
    omega
  have each := sumTo_le (n := t.count)
    (f := fun i => t.counted Node.spent i + t.counted Node.held i) (g := t.counted Node.grant)
    (by
      intro i hi
      have := h.budget i hi
      simp only [Tree.counted]; split <;> omega)
  rw [sumTo_add] at each
  simp only [Tree.consumed]; omega

/-- What an accepted event adds to the spending. -/
def spends (t : Tree) (e : Event) : Nat :=
  match e with
  | .spend _ units => if (step t e).2 = .none then units else 0
  | _ => 0

theorem counted_same {t u : Tree} (hc : u.count = t.count)
    (h : ∀ i, i < t.count → (u.node i).spent = (t.node i).spent ∧
      ((u.node i).status = .closed ↔ (t.node i).status = .closed)) : u.consumed = t.consumed := by
  simp only [Tree.consumed, hc]
  refine sumTo_congr fun i hi => ?_
  simp only [Tree.counted, (h i hi).1, ne_eq, (h i hi).2]

theorem set_same {t : Tree} {id : Nat} {n : Node} (spent : n.spent = (t.node id).spent)
    (closed : n.status = .closed ↔ (t.node id).status = .closed) :
    (t.set id n).consumed = t.consumed := by
  refine counted_same rfl fun i _ => ?_
  simp only [Tree.set]; split
  · next e => subst e; exact ⟨spent, closed⟩
  · exact ⟨rfl, Iff.rfl⟩

/-- E6: a close moves the spending of the closed node to its parent and loses none of it. -/
theorem stopped_keeps_spending {t : Tree} (h : Good t) (id : Nat) :
    (stopped t id).1.consumed = t.consumed := by
  unfold stopped refuse
  simp only
  repeat' split
  all_goals first
    | rfl
    | skip
  · next inside busy root =>
    subst root
    simp only [Tree.consumed]
    refine sumTo_congr (n := t.count) fun i _ => ?_
    by_cases e : i = 0 <;> simp [Tree.counted, Tree.set, e]
  · next inside busy root =>
    have hi : id < t.count := by omega
    have closing : (t.node id).status = .closing := by
      apply Classical.byContradiction; intro c; exact busy (by simp [c])
    have shape := h.shape id (by omega) hi
    have away : (t.node id).parent ≠ id := by omega
    have back : id ≠ (t.node id).parent := by omega
    have above : (t.node (t.node id).parent).status ≠ .closed := by
      intro c; have := h.leaves id (by omega) hi c; rw [closing] at this; cases this
    -- First the child leaves the count, then its parent takes over the spending.
    have a := sumTo_change (f := t.counted Node.spent)
      (g := fun j => if j = id then 0 else t.counted Node.spent j) hi fun j _ e => by simp [e]
    have b := sumTo_change (f := fun j => if j = id then 0 else t.counted Node.spent j)
      (g := fun j => if j = (t.node id).parent then (t.node j).spent + (t.node id).spent
        else if j = id then 0 else t.counted Node.spent j)
      (show (t.node id).parent < t.count by omega) fun j _ e => by simp [e]
    have x : t.counted Node.spent id = (t.node id).spent := by simp [Tree.counted, closing]
    have y : t.counted Node.spent (t.node id).parent = (t.node (t.node id).parent).spent := by
      simp [Tree.counted, above]
    simp only [ite_true, away, ite_false, x, y] at a b
    simp only [Tree.consumed]
    refine Eq.trans (sumTo_congr (n := t.count) (g := fun j =>
      if j = (t.node id).parent then (t.node j).spent + (t.node id).spent
      else if j = id then 0 else t.counted Node.spent j) fun i _ => ?_) (by omega)
    by_cases p : i = (t.node id).parent
    · subst p; simp [Tree.counted, Tree.set, above]
    · by_cases e : i = id
      · subst e; simp [Tree.counted, Tree.set, p, root]
      · simp [Tree.counted, Tree.set, p, e]

/-- E6: the spending of a tree is exactly what its accepted `spend` events add. -/
theorem step_counts_spending {t : Tree} (h : Good t) (e : Event) :
    (step t e).1.consumed = t.consumed + spends t e := by
  cases e with
  | stopped id => simpa [step, spends] using stopped_keeps_spending h id
  | spawn caller p grant =>
    simp only [step, spawn, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | skip
    simp only [Tree.consumed, sumTo, Nat.add_zero]
    have new : ∀ paid child : Node, child.spent = 0 → Tree.counted
        { (t.set p paid).set t.count child with count := t.count + 1 } Node.spent t.count = 0 := by
      intro paid child c; simp only [Tree.counted, Tree.set, ite_true, c]; split <;> rfl
    rw [new _ _ rfl, Nat.add_zero]
    refine sumTo_congr fun i hi => ?_
    have : i ≠ t.count := by omega
    have ne : p ≠ t.count := by omega
    by_cases e : i = p <;> simp [Tree.counted, Tree.set, e, this, ne]
  | close caller id =>
    simp only [step, close, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | skip
    all_goals
    refine counted_same rfl fun i _ => ?_
    simp only [Tree.mark]; split
    · next m =>
      refine ⟨rfl, ?_⟩
      simp only [reduceCtorEq, false_iff]; intro e; simp [e, Status.isOpen] at m
    · exact ⟨rfl, Iff.rfl⟩
  | budget caller id grant =>
    simp only [step, setBudget, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | skip
    · exact set_same rfl Iff.rfl
    · refine counted_same rfl fun i _ => ?_
      simp only [Tree.set]
      repeat' split
      all_goals first
        | exact ⟨rfl, Iff.rfl⟩
        | next e => subst e; exact ⟨rfl, Iff.rfl⟩
        | next _ e => subst e; exact ⟨rfl, Iff.rfl⟩
  | spend id units =>
    simp only [step, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | (simp_all; done)
      | skip
    next inside r room _ =>
    have r : (t.node id).status = .running := by
      apply Classical.byContradiction; intro c; exact r c
    have := sumTo_change (f := t.counted Node.spent) (g := Tree.counted
      (t.set id { t.node id with spent := (t.node id).spent + units }) Node.spent)
      (show id < t.count by omega) fun j _ e => by simp [Tree.counted, Tree.set, e]
    simp only [Tree.consumed]
    simp only [Tree.counted, Tree.set, r, ite_true, ne_eq, reduceCtorEq, not_false_eq_true,
      or_true] at this ⊢
    omega
  | start id =>
    simp only [step, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | (refine set_same rfl ?_; simp_all)
  | read id pending =>
    simp only [step, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | (refine set_same rfl ?_; simp only [reduceCtorEq, false_iff]; intro e
         simp_all [Status.started])
  | finish id outcome =>
    simp only [step, refuse, spends]
    repeat' split
    all_goals first
      | rfl
      | (refine set_same rfl ?_; cases outcome <;> simp_all [Outcome.status])
  | message sender target =>
    simp only [step, message, refuse, spends]
    cases sender <;> simp only <;> (repeat' split)
    all_goals first
      | rfl
      | exact set_same rfl Iff.rfl
  | routed id revision =>
    simp only [step, refuse, spends]
    split
    · rfl
    · exact set_same rfl Iff.rfl
  | deliver id known => simp only [step, refuse, spends]; (repeat' split) <;> rfl
  | recover id => simp only [step, refuse, spends]; (repeat' split) <;> rfl
  | interrupt caller id => simp only [step, refuse, spends]; (repeat' split) <;> rfl
  | stop_next => simp only [step, spends]; split <;> rfl

/-- What a run spent. -/
def spentBy (t : Tree) : List Event → Nat
  | [] => 0
  | e :: es => spends t e + spentBy (step t e).1 es

/-- E6, for every run: however many agents a tree makes, regrants and closes, all of them
together spend within the root's grant. -/
theorem run_spends_within (es : List Event) {t : Tree} (h : Good t) :
    t.consumed + spentBy t es ≤ ((run t es).node 0).grant := by
  induction es generalizing t with
  | nil => simpa [spentBy, run] using consumed_within_grant h
  | cons e es ih =>
    have := ih (good_step h e)
    rw [step_counts_spending h e] at this
    simp only [spentBy, run]; omega

/-- The laws of every tree, from its first event. -/
theorem tree_keeps_laws (limits : Limits) (policy : Policy) (budget : Nat) (es : List Event) :
    Good (run (initial limits policy budget) es) ∧
      spentBy (initial limits policy budget) es ≤
        ((run (initial limits policy budget) es).node 0).grant := by
  have h := good_initial limits policy budget
  have := run_spends_within es h
  exact ⟨good_run h es, by omega⟩

/-! ## The executable model

`lean --run Tree.lean CASES` reads one case per line: the depth, the unread cap, the width, the
slots, the root's budget and the two bounds of each action's rule, then the events. It prints the
plan and the changed table after each event. `tests/labs/tree_model_lab.zig` compares them with the
Zig core's, as AWS compares Cedar's Rust with its Lean model. -/

def parseCaller (t : String) : Option Caller :=
  if t = "h" then some .host else t.toNat?.map .agent

def parseEvent (t : String) : Option Event := do
  let parts := t.splitOn ","
  let nat (i : Nat) : Option Nat := (parts[i]?).bind String.toNat?
  let caller (i : Nat) : Option Caller := (parts[i]?).bind parseCaller
  match parts[0]? with
  | some "spawn" => return .spawn (← caller 1) (← nat 2) (← nat 3)
  | some "start" => return .start (← nat 1)
  | some "message" => return .message (← caller 1) (← nat 2)
  | some "read" => return .read (← nat 1) ((parts.drop 2).filterMap String.toNat?)
  | some "completed" => return .finish (← nat 1) .completed
  | some "interrupted" => return .finish (← nat 1) .interrupted
  | some "failed" => return .finish (← nat 1) .failed
  | some "deliver" => return .deliver (← nat 1) ((← nat 2) = 1)
  | some "routed" => return .routed (← nat 1) (← nat 2)
  | some "recover" => return .recover (← nat 1)
  | some "spend" => return .spend (← nat 1) (← nat 2)
  | some "budget" => return .budget (← caller 1) (← nat 2) (← nat 3)
  | some "interrupt" => return .interrupt (← caller 1) (← nat 2)
  | some "close" => return .close (← caller 1) (← nat 2)
  | some "stop" => return .stop_next
  | some "stopped" => return .stopped (← nat 1)
  | _ => none

def last {α : Type} [Repr α] (x : α) : String := (reprStr x).splitOn "." |>.getLast!

def renderPlan : Plan → String
  | .none => "none"
  | .refused why => "refused " ++ last why
  | .created id => s!"created {id}"
  | .admit => "admit"
  | .existing => "existing"
  | .take seq => s!"take {seq}"
  | .route revision => s!"route {revision}"
  | .interrupt => "interrupt"
  | .close => "close"
  | .stop id => s!"stop {id}"
  | .dropped messages => s!"dropped {messages}"

def renderNode (n : Node) : String :=
  s!"{n.parent},{n.depth},{last n.status},{n.unread},{n.live},{n.grant},{n.spent},{n.held}," ++
    s!"{n.revision},{n.routed}"

/-- The nodes that the event changed, with their ids. -/
def renderChange (before after : Tree) : String :=
  let ids := (List.range after.count).filter fun i =>
    before.count ≤ i || before.node i ≠ after.node i
  String.join (ids.map fun i => s!" {i}:{renderNode (after.node i)}")

/-- The same table, read once from an array instead of through a chain of changes. -/
def Tree.flat (t : Tree) : Tree :=
  let nodes := (List.range t.count).toArray.map t.node
  { t with node := fun i => nodes.getD i {} }

/-- A parked node holds no slot of its depth. The host parks nodes, not `step`. -/
def parkEvent (t : Tree) (token : String) : Option Tree :=
  match token.splitOn "," with
  | ["park", i, b] => do
    let i ← i.toNat?
    if t.count ≤ i then return t
    return t.set i { t.node i with parked := b = "1" }
  | _ => none

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let numbers := (tokens.take 13).filterMap String.toNat?
  let [depth, unread, width, slots, budget, du, dd, iu, id, cu, cd, bu, bd] := numbers
    | return "bad limits"
  let policy : Policy :=
    { delegate := ⟨du, dd⟩, interrupt := ⟨iu, id⟩, close := ⟨cu, cd⟩, budget := ⟨bu, bd⟩ }
  let mut t := initial { depth, unread, width, slots } policy budget
  let mut out := ""
  for token in tokens.drop 13 do
    if let some parked := parkEvent t token then
      t := parked.flat
      out := out ++ "parked;"
      continue
    let some event := parseEvent token | return s!"bad event {token}"
    let (next, plan) := step t event
    out := out ++ renderPlan plan ++ renderChange t next ++ ";"
    t := next.flat
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Tree.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
