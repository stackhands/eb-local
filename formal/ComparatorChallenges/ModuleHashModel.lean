/-
  Data invariants for hashModuleTreeNormalized in src/closure_plan.zig.
-/

def chunkLen : Nat := 65536

def moduleByteLimit : Nat := 16777216

def modelChunk : Nat := 3

def modelLimit : Nat := 4

def pat : List Nat := [1, 1]

def marker : List Nat := [2]

def findFrom (pat data : List Nat) (i fuel : Nat) : Option Nat :=
  match fuel with
  | 0 => none
  | fuel + 1 =>
    if i + pat.length > data.length then none
    else if (data.drop i).take pat.length == pat then some i
    else findFrom pat data (i + 1) fuel

def replace (pat data : List Nat) (fuel : Nat) : List Nat :=
  match fuel with
  | 0 => data
  | fuel + 1 =>
    match findFrom pat data 0 (data.length + 1) with
    | none => data
    | some i =>
      data.take i ++ marker ++ replace pat (data.drop (i + pat.length)) fuel

def consume (pat window : List Nat) (keepOverlap : Bool) (i : Nat)
    (flushed : List Nat) (fuel : Nat) : List Nat × List Nat :=
  match fuel with
  | 0 => (flushed, [])
  | fuel + 1 =>
    match findFrom pat window i (window.length + 1) with
    | some idx =>
      consume pat window keepOverlap (idx + pat.length)
        (flushed ++ (window.drop i).take (idx - i) ++ marker) fuel
    | none =>
      let rem := window.length - i
      let keep := if keepOverlap then min rem (pat.length - 1) else 0
      let flushEnd := window.length - keep
      let more := if flushEnd > i then (window.drop i).take (flushEnd - i) else []
      let kept := if keep = 0 then [] else window.drop (window.length - keep)
      (flushed ++ more, kept)

def fold (pat data : List Nat) (chunk limit : Nat) (keepOverlap : Bool)
    (pos : Nat) (carry out : List Nat) (total fuel : Nat) : Option (List Nat) :=
  match fuel with
  | 0 => none
  | fuel + 1 =>
    if pos >= data.length then some (out ++ carry)
    else
      let room := chunk - carry.length
      if room = 0 then none
      else
        let n := min room (data.length - pos)
        let fresh := (data.drop pos).take n
        let window := carry ++ fresh
        let nxt := total + n
        if nxt > limit then none
        else
          let step := consume pat window keepOverlap 0 [] (window.length + 1)
          fold pat data chunk limit keepOverlap (pos + n) step.2 (out ++ step.1) nxt fuel

def run (data : List Nat) : Option (List Nat) :=
  fold pat data modelChunk modelLimit true 0 [] [] 0 (data.length + 2)

def spec (data : List Nat) : List Nat :=
  replace pat data (data.length + 2)

def ofLen : Nat → List (List Nat)
  | 0 => [[]]
  | n + 1 =>
    let prev := ofLen n
    prev.foldl (fun acc s => acc ++ [0 :: s, 1 :: s]) []

def through : Nat → List (List Nat)
  | 0 => ofLen 0
  | n + 1 => through n ++ ofLen (n + 1)

def agrees (s : List Nat) : Bool :=
  let got := run s
  if s.length > modelLimit then got == none else got == some (spec s)
