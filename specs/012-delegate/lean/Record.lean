/-
What a delegated command changed, for any base, any tree and any depth of directories.

The base holds only the edits that the sandbox made over its mount, and the command sees a scratch
tree of them. `record` turns the tree it left into changes against the mount, as `record` in
`src/workspace/record.zig` does. `state` is what Zembed's merge reads at one path of such changes
(`src/files/overlay.zig` in Zembed, `Sorted.state`). The laws compare the two at every path: a path
that the command left alone reads as the base reads there, and one that it changed reads as the
command left it. `tests/labs/record_model_lab.zig` compares `record` with the Zig code.
-/

/-- A path below the mount, its last name first. -/
abbrev Path := List Nat

/-- The directories above a path, nearest first. -/
def above : Path → List Path
  | [] => []
  | [_] => []
  | _ :: parent => parent :: above parent

/-- What a tree holds at a path: a file by its bytes, a link by its target, or a directory. -/
inductive Entry where
  | file (data : Nat)
  | link (target : Nat)
  | directory
  deriving DecidableEq

inductive Kind where
  | file | link | directory
  deriving DecidableEq

def Entry.kind : Entry → Kind
  | .file _ => .file
  | .link _ => .link
  | .directory => .directory

structure Changes where
  /-- Every path that an edit names, so a search ends. -/
  paths : List Path
  /-- Bytes and mode. -/
  files : Path → Option (Nat × Nat)
  links : Path → Option Nat
  directories : Path → Bool
  deleted : Path → Bool
  /-- Modes of directories, the mount's included. -/
  modes : Path → Option Nat
  /-- The directory of the mount that stands at a path. -/
  moved : Path → Option Nat

abbrev Tree := Path → Option Entry

/-! ## The scratch tree -/

/-- What the base itself puts at a path. -/
def Changes.kind (b : Changes) (p : Path) : Option Kind :=
  if (b.links p).isSome then some .link
  else if (b.files p).isSome then some .file
  else if b.directories p then some .directory
  else none

/-- A directory of the mount that the base shows: it holds an edit, or it moved here. -/
def Changes.mounted (b : Changes) (p : Path) : Bool :=
  (b.moved p).isSome ||
    b.paths.any fun q => (above q).contains p && ((b.kind q).isSome || (b.moved q).isSome)

/-- What the command finds. -/
def start (b : Changes) : Tree := fun p =>
  match b.links p, b.files p with
  | some target, _ => some (.link target)
  | none, some (data, _) => some (.file data)
  | none, none => if b.directories p || b.mounted p then some .directory else none

/-- `start`, from the base's own names. -/
def Changes.began (b : Changes) (p : Path) : Option Kind :=
  match b.kind p with
  | some k => some k
  | none => if b.mounted p then some .directory else none

/-! ## The record -/

def newFile : Nat := 0o644

/-- A path the command removed or replaced. A directory that is gone needs no mark. -/
def dropped (began now : Option Kind) : Bool :=
  match began, now with
  | none, _ => false
  | some .directory, none => false
  | some a, now => now ≠ some a

def record (b : Changes) (t : Tree) : Changes where
  paths := b.paths
  files p := match t p with
    | some (.file data) => some (data, ((b.files p).map (·.2)).getD newFile)
    | _ => none
  links p := match t p with
    | some (.link target) => some target
    | _ => none
  directories p := t p = some .directory && (!b.mounted p || (b.kind p).isSome)
  deleted p := b.deleted p || dropped (b.began p) ((t p).map Entry.kind)
  modes p := if (b.kind p).isSome && t p ≠ some .directory then none else b.modes p
  moved p := if t p = some .directory then b.moved p else none

/-! ## What the merge reads -/

inductive State where
  /-- The mount's own entry, if any, with a directory's new mode. -/
  | lower (mode : Option Nat)
  | gone
  | moved (source : Nat)
  /-- `hides` says that nothing of the mount shows below. -/
  | file (data mode : Nat) (hides : Bool)
  | link (target : Nat) (hides : Bool)
  | directory (mode : Option Nat) (hides : Bool)
  deriving DecidableEq

/-- Whether the changes delete a path or a directory above it, below any move's target. -/
def Changes.covers (c : Changes) : Path → Bool
  | [] => false
  | name :: parent =>
    c.deleted (name :: parent) || (!parent.isEmpty && (c.moved parent).isNone && c.covers parent)

def Changes.state (c : Changes) (p : Path) : State :=
  match c.moved p with
  | some source => .moved source
  | none => match c.files p with
    | some (data, mode) => .file data mode (c.covers p)
    | none => match c.links p with
      | some target => .link target (c.covers p)
      | none =>
        if c.directories p then .directory (c.modes p) (c.covers p)
        else if c.covers p then .gone
        else .lower (c.modes p)

/-- What Zembed's `fs.changes` keeps of its own record: one entry at a path, and modes only for
directories. -/
structure Changes.Good (b : Changes) : Prop where
  file : ∀ p, (b.files p).isSome →
    b.links p = none ∧ b.directories p = false ∧ b.moved p = none ∧ b.modes p = none
  link : ∀ p, (b.links p).isSome →
    b.files p = none ∧ b.directories p = false ∧ b.moved p = none ∧ b.modes p = none
  moved : ∀ p, (b.moved p).isSome → b.directories p = false

variable {b : Changes} {t : Tree} {p : Path}

theorem began_is_start (b : Changes) (p : Path) : (start b p).map Entry.kind = b.began p := by
  unfold start Changes.began Changes.kind
  cases b.links p <;> cases b.files p <;> cases b.directories p <;> cases b.mounted p <;>
    simp [Entry.kind]

theorem dropped_self (k : Option Kind) : dropped k k = false := by
  rcases k with _ | k
  · rfl
  · cases k <;> simp [dropped]

/-- Whether the command left the kind of a path. -/
def Kept (b : Changes) (t : Tree) (p : Path) : Prop :=
  (t p).map Entry.kind = (start b p).map Entry.kind

theorem kept_deleted (h : Kept b t p) : (record b t).deleted p = b.deleted p := by
  simp only [record, Kept] at *
  rw [h, began_is_start, dropped_self, Bool.or_false]

theorem kept_moved (g : b.Good) (h : Kept b t p) : (record b t).moved p = b.moved p := by
  cases m : b.moved p with
  | none => simp [record, m]
  | some source =>
    have links := g.link p; have files := g.file p
    have stands : start b p = some .directory := by
      have : b.mounted p = true := by simp [Changes.mounted, m]
      cases l : b.links p <;> cases f : b.files p <;> simp_all [start]
    have : t p = some .directory := by
      rw [Kept, stands] at h
      cases e : t p with
      | none => simp [e] at h
      | some x => cases x <;> simp_all [Entry.kind]
    simp [record, m, this]

theorem covers_cons (c : Changes) (name : Nat) (parent : Path) : c.covers (name :: parent) =
    (c.deleted (name :: parent) || (!parent.isEmpty && (c.moved parent).isNone && c.covers parent)) :=
  rfl

theorem kept_covers (g : b.Good) : ∀ p : Path, Kept b t p → (∀ q ∈ above p, Kept b t q) →
    (record b t).covers p = b.covers p := by
  intro p
  induction p with
  | nil => intros; rfl
  | cons name parent ih =>
    intro own up
    have here := kept_deleted own
    cases parent with
    | nil => simp [Changes.covers, here]
    | cons name' parent' =>
      have near := up (name' :: parent') (by simp [above])
      have rest := ih near fun q hq => up q (by simp [above, hq])
      rw [covers_cons _ name, rest, covers_cons b name, here, kept_moved g near]

/-- A path that the command left alone, below directories that it left standing, reads as the base
reads there. A newer edit of the cell at that path therefore stays. -/
theorem untouched (g : b.Good) (own : t p = start b p) (up : ∀ q ∈ above p, Kept b t q) :
    (record b t).state p = b.state p := by
  have kept : Kept b t p := by rw [Kept, own]
  have covers := kept_covers g p kept up
  have moved := kept_moved g kept
  have links := g.link p; have files := g.file p; have moves := g.moved p
  unfold Changes.state
  rw [covers, moved]
  cases m : b.moved p with
  | some source => rfl
  | none =>
    cases l : b.links p <;> cases f : b.files p <;> cases d : b.directories p <;>
      cases r : b.mounted p <;> simp_all [record, start, Changes.kind]

/-- A command that changes nothing records its base, whatever the base deletes or moves. -/
theorem idle_command (g : b.Good) (p : Path) : (record b (start b)).state p = b.state p :=
  untouched g rfl fun _ _ => rfl

/-- A file reads as the command left it. One that the base had keeps its mode. -/
theorem written (h : t p = some (.file data)) : ∃ hides, (record b t).state p =
    .file data (((b.files p).map (·.2)).getD newFile) hides := by
  simp [record, Changes.state, h]

theorem linked (h : t p = some (.link target)) :
    ∃ hides, (record b t).state p = .link target hides := by
  simp [record, Changes.state, h]

/-- A new directory reads as one. -/
theorem made (new : start b p = none) (h : t p = some .directory) :
    ∃ mode hides, (record b t).state p = .directory mode hides := by
  have : b.mounted p = false ∧ b.moved p = none := by
    have began := began_is_start b p
    rw [new] at began
    have : b.mounted p = false := by
      unfold Changes.began at began
      cases k : b.kind p <;> cases m : b.mounted p <;> simp_all
    exact ⟨this, by simp_all [Changes.mounted]⟩
  simp [record, Changes.state, h, this]

/-- A file or a link of the base that the command removed is gone, and the mount's own file at that
path does not show again. -/
theorem removed (below : p ≠ []) (old : b.began p = some .file ∨ b.began p = some .link) (h : t p = none) :
    (record b t).state p = .gone := by
  have : (record b t).deleted p = true := by
    rcases old with old | old <;> simp [record, old, h, dropped]
  have covers : (record b t).covers p = true := by
    cases p with
    | nil => exact absurd rfl below
    | cons => simp [Changes.covers, this]
  unfold Changes.state
  rw [covers]
  simp [record, h]

/-- A path whose kind the command changed hides what the mount holds there and below. -/
theorem replaced (below : p ≠ []) (old : (b.began p).isSome) (new : (t p).isSome) (h : ¬Kept b t p) :
    (record b t).covers p = true := by
  have : (record b t).deleted p = true := by
    rw [Kept, began_is_start] at h
    cases o : b.began p with
    | none => simp [o] at old
    | some a =>
      cases n : t p with
      | none => simp [n] at new
      | some e => cases a <;> simp_all [record, dropped]
  cases p with
  | nil => exact absurd rfl below
  | cons => simp [Changes.covers, this]

/-! ## The executable model

`lean --run Record.lean CASES` reads one case per line: the edits of a base and the entries of a
tree, each as `letter,path,value` with a path such as `2.1` for `/2/1`. It prints what the record
holds at every path of up to three names from 1 and 2, and `tests/labs/record_model_lab.zig`
compares it with the Zig code's. -/

def set {α : Type} (f : Path → α) (p : Path) (x : α) : Path → α :=
  fun q => if q = p then x else f q

def readPath (text : String) : Path := ((text.splitOn ".").filterMap String.toNat?).reverse

def renderPath (p : Path) : String := ".".intercalate (p.reverse.map toString)

def readToken (b : Changes) (t : Tree) (token : String) : Option (Changes × Tree) := do
  let [letter, path, x, y] := token.splitOn "," | none
  let p := readPath path
  let x ← x.toNat?; let y ← y.toNat?
  let b' := { b with paths := p :: b.paths }
  match letter with
  | "f" => return ({ b' with files := set b.files p (some (x, y)) }, t)
  | "l" => return ({ b' with links := set b.links p (some x) }, t)
  | "d" => return ({ b' with directories := set b.directories p true }, t)
  | "x" => return ({ b' with deleted := set b.deleted p true }, t)
  | "m" => return ({ b' with modes := set b.modes p (some x) }, t)
  | "r" => return ({ b' with moved := set b.moved p (some x) }, t)
  | "F" => return (b, set t p (some (.file x)))
  | "L" => return (b, set t p (some (.link x)))
  | "D" => return (b, set t p (some .directory))
  | _ => none

def everyPath : List Path :=
  let one : List Path := [[1], [2]]
  let two := one.flatMap fun p => [1 :: p, 2 :: p]
  one ++ two ++ two.flatMap fun p => [1 :: p, 2 :: p]

def render (c : Changes) (p : Path) : String :=
  let file := match c.files p with | some (d, m) => s!"f{d}/{m}" | none => ""
  let link := match c.links p with | some x => s!"l{x}" | none => ""
  let mode := match c.modes p with | some x => s!"m{x}" | none => ""
  let moved := match c.moved p with | some x => s!"r{x}" | none => ""
  let directory := if c.directories p then "d" else ""
  let deleted := if c.deleted p then "x" else ""
  s!"{renderPath p}:{file}{link}{directory}{deleted}{mode}{moved};"

def answer (line : String) : String := Id.run do
  let mut b : Changes := ⟨[], fun _ => none, fun _ => none, fun _ => false, fun _ => false,
    fun _ => none, fun _ => none⟩
  let mut t : Tree := fun _ => none
  for token in (line.splitOn " ").filter (· ≠ "") do
    let some (b', t') := readToken b t token | return s!"bad token {token}"
    b := b'; t := t'
  return String.join (everyPath.map (render (record b t)))

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Record.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
