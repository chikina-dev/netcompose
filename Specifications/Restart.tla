------------------------------ MODULE Restart ------------------------------
EXTENDS Naturals
\* Published, network-free container. One original failure and one possible retry.
\* DB interruptions are transient. 'after' interrupts SQL before COMMIT.
VARIABLES phase, attempts
vars == <<phase, attempts>>
Waiting == phase \in {"armed", "deferred"}
Pending == phase \in {"pending", "stopPending"}
HandedOff == phase \in {"handoff", "handoffStopped"}
Stopped == phase \in {"stopped", "stopPending", "closedStopped", "handoffStopped"}
View == [tries |-> attempts, launches |-> attempts + 1,
         running |-> phase \in {"running","replacement"},
         saved |-> ~(phase = "running" \/ Pending \/ HandedOff),
         handoff |-> HandedOff,
         manual |-> Stopped, scheduled |-> Waiting]
State == [phase |-> phase, attempts |-> attempts, view |-> View]

Emit(label, src, dst) == TRUE
Label(a, o) == [action |-> a, outcome |-> o]
Report(a, o) == Emit(Label(a, o), State, State')
Go(p, n) == phase' = p /\ attempts' = n
Init == /\ phase = "running" /\ attempts = 0
        /\ Emit(Label("launch","ok"), State, State)

ExitOK == /\ phase \in {"running", "replacement"}
          /\ Go(IF attempts = 0 THEN "armed" ELSE "exhausted", attempts)
          /\ Report("exit7", "ok")
ExitFailed == /\ phase \in {"running", "replacement"} /\ Go("pending",attempts)
              /\ \E cut \in {"before","after"} : Report("exit7",cut)

Save == /\ Pending
        /\ Go(IF Stopped THEN "stopped" ELSE IF attempts = 0 THEN "armed" ELSE "exhausted", attempts)
        /\ Report("save","ok")
SaveFailed == /\ Pending /\ UNCHANGED vars
              /\ \E cut \in {"before","after"} : Report("save",cut)

Dispatch == /\ Waiting /\ Go("replacement",1) /\ Report("dispatch","ok")
Interrupted == \E o \in {"before","after"} :
    /\ Waiting /\ Go("deferred",0) /\ Report("dispatch",o)

Stop == /\ phase \in {"pending","armed","deferred","replacement","exhausted"}
        /\ Go(IF Pending THEN "stopPending" ELSE "stopped",attempts)
        /\ Report("stop","ok")
Race == /\ phase = "armed"
        /\ \E winner \in {0,1} : Go("stopped",winner)
        /\ Report("stopAndDeadline","raced")
Shutdown == /\ Pending
            /\ Go(IF Stopped THEN "closedStopped" ELSE "closed",attempts)
            /\ Report("shutdown","ok")
Defer == /\ Pending
         /\ Go(IF Stopped THEN "handoffStopped" ELSE "handoff",attempts)
         /\ \E cut \in {"before","after"} : Report("shutdown",cut)
Replay == /\ HandedOff /\ Go(IF Stopped THEN "closedStopped" ELSE "closed",attempts)
          /\ Report("replay","ok")
Read == UNCHANGED vars /\ Report("read","ok")

Next == ExitOK \/ ExitFailed \/ Save \/ SaveFailed \/ Dispatch \/ Interrupted
        \/ Stop \/ Race \/ Shutdown \/ Defer \/ Replay \/ Read
Done == phase \in {"closed","closedStopped"}
Spec == Init /\ [][Next]_vars /\ WF_vars(Save) /\ WF_vars(Dispatch) /\ WF_vars(Replay)
Safe == /\ attempts \in 0..1 /\ (Waiting => attempts = 0)
        /\ (HandedOff => ~View.scheduled /\ ~View.running)
        /\ (Done => View.saved) /\ (Stopped => ~View.running /\ ~View.scheduled)
Progress == /\ ((Pending \/ HandedOff) ~> View.saved) /\ (Waiting ~> (attempts = 1 \/ Stopped))
=============================================================================
