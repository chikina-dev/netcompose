--------------------------- MODULE Recovery ---------------------------
EXTENDS Naturals
\* A protected subnet with no NIC, or an isolated sibling during a network outage.
VARIABLES scope, member, pending, reserved, rotated, launches
vars == <<scope, member, pending, reserved, rotated, launches>>
State == [scope |-> scope, member |-> member, pending |-> pending,
          reserved |-> reserved, rotated |-> rotated, launches |-> launches]
Emit(label, src, dst) == TRUE
Label(a,o) == [action |-> a, outcome |-> o]
Report(a,o) == Emit(Label(a,o), State, State')
Protected == scope = "protected"
Init == /\ scope \in {"protected","isolated"}
        /\ member = "original" /\ reserved = Protected
        /\ pending = FALSE /\ rotated = FALSE /\ launches = 0
        /\ Emit(Label("open","ok"),State,State)

Release == /\ Protected /\ (member = "original" \/ pending)
           /\ member' = "free" /\ UNCHANGED <<scope,rotated,launches>>
           /\ \/ pending' = FALSE /\ reserved' = FALSE /\ Report("release","ok")
              \/ pending' = TRUE /\ UNCHANGED reserved /\ Report("release","before")
              \/ pending' = TRUE /\ reserved' = FALSE /\ Report("release","after")
Reopen == /\ Protected /\ member = "free" /\ ~rotated
          /\ rotated' = TRUE /\ pending' = FALSE /\ reserved' = FALSE
          /\ UNCHANGED <<scope,member,launches>> /\ Report("reopen","ok")
Replace == /\ Protected /\ member = "free" /\ ~pending
           /\ member' = "replacement" /\ reserved' = TRUE /\ launches' = 1
           /\ UNCHANGED <<scope,rotated,pending>> /\ Report("replace","ok")
Stale == /\ member = "replacement" /\ UNCHANGED vars /\ Report("stale","ok")
Late == /\ rotated /\ Protected /\ UNCHANGED vars /\ Report("late","ok")

Reconnect == /\ ~Protected /\ ~rotated /\ UNCHANGED <<scope,member,pending>>
             /\ \/ rotated' = TRUE /\ reserved' = TRUE /\ launches' = 1 /\ Report("start","ok")
                \/ UNCHANGED <<rotated,reserved,launches>> /\ Report("start","before")
Reject == /\ ((Protected /\ member = "original") \/ (~Protected /\ rotated))
          /\ UNCHANGED vars /\ Report("reject","ok")
Read == UNCHANGED vars /\ Report("read","ok")
Next == Release \/ Reopen \/ Replace \/ Stale \/ Late \/ Reconnect \/ Reject \/ Read
Spec == Init /\ [][Next]_vars /\ WF_vars(Release /\ pending' = FALSE) /\ WF_vars(Reconnect /\ rotated')
Safe == /\ (pending => member = "free")
        /\ (member = "free" /\ ~pending => ~reserved)
        /\ (member = "replacement" => reserved /\ ~pending)
        /\ (~Protected => (launches = 1) = rotated)
        /\ (Protected /\ member = "original" => reserved /\ launches = 0)
Progress == /\ (pending ~> ~pending)
            /\ (~Protected ~> rotated)
=======================================================================
