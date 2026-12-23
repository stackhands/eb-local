/-
  Data invariants for the signal wait in LATE_WRITER in tests/test_child_pgroup_reap_cli.py.
-/

inductive Phase where
  | start
  | wait
  | seen
  | done
  deriving DecidableEq, Repr

structure Worker where
  phase : Phase
  delivered : Bool
  pipe : Bool
  reported : Bool
  wakeup : Bool
  deriving DecidableEq, Repr

def deliverEarly (w : Worker) : Worker :=
  if w.phase = Phase.start && !w.delivered then
    { w with delivered := true, pipe := w.wakeup }
  else
    w

def enter (w : Worker) : Worker :=
  if w.phase = Phase.start then
    { w with phase := if w.pipe then Phase.seen else Phase.wait }
  else
    w

def deliverDuring (w : Worker) : Worker :=
  if w.phase = Phase.wait && !w.delivered then
    { w with phase := Phase.seen, delivered := true, pipe := true }
  else
    w

def report (w : Worker) : Worker :=
  if w.phase = Phase.seen then
    { w with phase := Phase.done, reported := true }
  else
    w

def lost (w : Worker) : Worker :=
  if w.phase = Phase.wait && w.delivered && !w.pipe && !w.wakeup then
    { w with phase := Phase.done }
  else
    w

def armed : Worker :=
  { phase := Phase.start, delivered := false, pipe := false, reported := false, wakeup := true }

theorem early_delivery_is_seen :
    (enter (deliverEarly armed)).phase = Phase.seen := by
  decide

theorem early_delivery_reports :
    (report (enter (deliverEarly armed))).reported = true := by
  decide

theorem delivery_during_poll_reports :
    (report (deliverDuring (enter armed))).reported = true := by
  decide

theorem armed_wait_is_not_lost :
    (lost (enter (deliverEarly armed))).phase = Phase.seen := by
  decide
