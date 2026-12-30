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
    { w with phase := Phase.wait, delivered := true, pipe := false }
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

theorem delivery_during_poll_reports :
    (report (deliverDuring (enter armed))).reported = true := by
  decide
