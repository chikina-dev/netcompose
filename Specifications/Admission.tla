----------------------------- MODULE Admission -----------------------------
EXTENDS Naturals
\* One admitted launch, its dependency, a disjoint service and one retry.
\* Replacement is possible during observation and while queued, never under
\* the command's exclusive claim. An issued launch may outlive revocation.
VARIABLES phase, owner, expired, repairs, launches, retry
vars == <<phase, owner, expired, repairs, launches, retry>>
Pending == phase \in {"observing", "waiting", "preparing"}
Fresh == owner = "same" /\ ~expired
View == [phase |-> phase, repairs |-> repairs, launches |-> launches, retry |-> retry]
State == [owner |-> owner, expired |-> expired, view |-> View]
Emit(label, src, dst) == TRUE
Label(a) == [action |-> a, outcome |-> "ok"]
Report(a) == Emit(Label(a), State, State')

Init == /\ phase = "observing" /\ owner = "same" /\ expired = FALSE
        /\ repairs = 0 /\ launches = 0 /\ retry = TRUE
        /\ Emit(Label("register"), State, State)

Queue == /\ phase = "observing" /\ phase' = "waiting"
         /\ UNCHANGED <<owner, expired, repairs, launches, retry>>
         /\ Report("queue")
Replace == /\ phase \in {"observing","waiting"} /\ owner = "same"
           /\ owner' \in {"replacement", "dependency"}
           /\ UNCHANGED <<phase, expired, repairs, launches, retry>>
           /\ Report(owner')
Expire == /\ Pending /\ ~expired /\ expired' = TRUE
          /\ UNCHANGED <<phase, owner, repairs, launches, retry>>
          /\ Report("deadline")

Repair == /\ phase \in {"observing","waiting","revoked"}
          /\ IF Pending /\ Fresh
                THEN /\ phase' = "preparing" /\ repairs' = 1 /\ retry' = FALSE
                ELSE /\ phase' = "revoked" /\ UNCHANGED <<repairs, retry>>
          /\ UNCHANGED <<owner, expired, launches>>
          /\ Report("repair")
Grant == /\ (Pending \/ phase = "revoked")
         /\ phase' = IF Pending /\ Fresh THEN "executing" ELSE "revoked"
         /\ UNCHANGED <<owner, expired, repairs, launches, retry>>
         /\ Report("grant")
Dispatch == /\ phase \in {"executing","revoked"}
            /\ launches' = IF phase = "executing" THEN 1 ELSE launches
            /\ UNCHANGED <<phase, owner, expired, repairs, retry>>
            /\ Report("dispatch")
Revoke == /\ phase # "finished"
          /\ \E reason \in {"stop","disconnect","close"} :
              /\ phase' = "revoked"
              /\ UNCHANGED <<owner, expired, repairs, launches, retry>>
              /\ Report(reason)
Independent == UNCHANGED vars /\ Report("siblingStop")
Finish == /\ phase \in {"executing","revoked"} /\ phase' = "finished"
          /\ UNCHANGED <<owner, expired, repairs, launches, retry>>
          /\ Report("finish")

Next == Queue \/ Replace \/ Expire \/ Repair \/ Grant \/ Dispatch
        \/ Revoke \/ Independent \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Grant) /\ WF_vars(Finish)
Safe == /\ launches \in 0..1 /\ repairs \in 0..1
        /\ (owner # "same" => (retry /\ repairs = 0))
        /\ (~Fresh => launches = 0)
        /\ (phase = "executing" => Fresh)
Progress == Pending ~> (phase = "finished")
============================================================================
