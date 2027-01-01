----------------------------- MODULE Ownership -----------------------------
EXTENDS Naturals
\* One stopped owner. The same name can be reserved again after the old
\* transaction is settled, even while the original disk remains in place.
VARIABLES binding, decision, disk, receipt
vars == <<binding, decision, disk, receipt>>
State == [binding |-> binding, decision |-> decision, disk |-> disk, receipt |-> receipt]
Emit(label, src, dst) == TRUE
Label(a, o) == [action |-> a, outcome |-> o]
Report(a, o) == Emit(Label(a, o), State, State')

Init == /\ binding = "original" /\ decision = "open"
        /\ disk = "live" /\ receipt = "none"
        /\ Emit(Label("begin","ok"),State,State)
Decide == /\ decision = "open"
          /\ binding' = "free" /\ decision' = "committed"
          /\ UNCHANGED disk /\ receipt' = "pending"
          /\ Report("decide","ok")
Interrupted == /\ decision = "open" /\ UNCHANGED vars
               /\ Report("decide","before")
Settle == /\ decision = "committed" /\ decision' = "settled"
          /\ UNCHANGED <<binding,disk,receipt>> /\ Report("settle","ok")
Reserve == /\ binding = "free"
           /\ binding' = IF decision = "settled" THEN "reserved" ELSE "free"
           /\ UNCHANGED <<decision,disk,receipt>> /\ Report("reserve","ok")
Assign == /\ binding = "reserved" /\ binding' = "replacement"
          /\ UNCHANGED <<decision,disk,receipt>> /\ Report("assign","ok")
Move == /\ receipt = "pending" /\ disk' = "trash"
        /\ UNCHANGED <<binding,decision>>
        /\ \/ receipt' = "moved" /\ Report("move","ok")
           \/ receipt' = "pending" /\ Report("move","after")
Purge == /\ receipt = "moved" /\ disk' = "gone"
         /\ UNCHANGED <<binding,decision>>
         /\ \/ receipt' = "none" /\ Report("purge","ok")
            \/ receipt' = "moved" /\ Report("purge","after")
Replay == /\ disk = "gone" /\ receipt = "none" /\ UNCHANGED vars /\ Report("replay","ok")
Read == UNCHANGED vars /\ Report("read","ok")

Next == Decide \/ Interrupted \/ Settle \/ Reserve \/ Assign \/ Move \/ Purge \/ Replay \/ Read
MoveOK == Move /\ receipt' = "moved"
PurgeOK == Purge /\ receipt' = "none"
Spec == Init /\ [][Next]_vars /\ WF_vars(Settle) /\ WF_vars(MoveOK) /\ WF_vars(PurgeOK)
Safe == /\ ((binding = "original") <=> (decision = "open"))
        /\ (binding \in {"reserved","replacement"} => decision = "settled")
        /\ (binding # "original" /\ disk # "gone" => receipt # "none")
        /\ (receipt = "moved" => disk # "live")
        /\ (disk = "gone" => binding # "original")
Progress == (decision = "committed") ~> (decision = "settled" /\ receipt = "none" /\ disk = "gone")
============================================================================
