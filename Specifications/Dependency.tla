--------------------------- MODULE Dependency ---------------------------
EXTENDS Naturals
\* One owner, two VM generations. A command can wait while the dependency
\* becomes public, exits or starts again with the same disk.
VARIABLES guest, notice, consumed
vars == <<guest, notice, consumed>>

Ready == guest \in {"published", "replacement"}
View == [internal |-> guest # "exited", external |-> Ready,
         changed |-> guest = "replacement", sent |-> consumed]
State == [guest |-> guest, notice |-> notice, consumed |-> consumed, view |-> View]
Emit(label, src, dst) == TRUE
Label(a) == [action |-> a, outcome |-> "ok"]
Report(a) == Emit(Label(a), State, State')

Init == /\ guest = "staged" /\ notice = TRUE /\ consumed = FALSE
        /\ Emit(Label("stage"), State, State)
Publish == /\ guest = "staged" /\ guest' = "published"
           /\ UNCHANGED <<notice, consumed>> /\ Report("publish")
Exit == /\ guest = "published" /\ guest' = "exited"
        /\ UNCHANGED <<notice, consumed>> /\ Report("exit")
Restore == /\ guest = "exited" /\ guest' = "replacement"
           /\ UNCHANGED <<notice, consumed>> /\ Report("restore")
Lose == /\ notice /\ notice' = FALSE /\ UNCHANGED <<guest, consumed>> /\ Report("lose")
Scan == /\ ~notice /\ notice' = TRUE /\ UNCHANGED <<guest, consumed>> /\ Report("scan")
Attempt == /\ notice /\ ~consumed
           /\ consumed' = Ready /\ UNCHANGED <<guest, notice>> /\ Report("attempt")
Next == Publish \/ Exit \/ Restore \/ Lose \/ Scan \/ Attempt
Spec == Init /\ [][Next]_vars /\ WF_vars(Publish) /\ WF_vars(Restore)
        /\ WF_vars(Scan) /\ SF_vars(Attempt)
Safe == /\ consumed => guest # "staged"
        /\ View.external => View.internal
Progress == <>consumed
=========================================================================
