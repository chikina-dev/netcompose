-------------------------- MODULE Activation --------------------------
EXTENDS Naturals
\* One reused disk and one new disk form a group. A third running service
\* stays outside it. Only the first member has a one-attempt retry policy.
VARIABLES phase, job, stopped
vars == <<phase, job, stopped>>
Published == phase = "published"
Finished == Published /\ stopped /\ job = "done"
View == [decision |-> CASE phase = "staged" -> "open"
                        [] phase \in {"unknown","confirmed"} -> "commit"
                        [] OTHER -> "none",
         published |-> Published,
         first |-> CASE phase = "withdrawn" -> "stopped"
                     [] ~Published -> "starting"
                     [] job \in {"waiting","done"} -> "exited"
                     [] OTHER -> "running",
         second |-> CASE phase = "withdrawn" -> "absent"
                      [] stopped -> "stopped"
                      [] Published -> "running"
                      [] OTHER -> "starting",
         created |-> phase # "withdrawn",
         launches |-> IF job \in {"retry","done"} THEN 5 ELSE 4,
         terminal |-> Finished \/ phase = "withdrawn"]
State == [phase |-> phase, job |-> job, stopped |-> stopped, view |-> View]

Emit(label, src, dst) == TRUE
Label(a,o) == [action |-> a, outcome |-> o]
Report(a,o) == Emit(Label(a,o), State, State')
Init == /\ phase = "staged" /\ job = "running" /\ stopped = FALSE
        /\ Emit(Label("stage","ok"),State,State)

Decide == /\ phase = "staged" /\ UNCHANGED <<job, stopped>>
          /\ \/ phase' = "confirmed" /\ Report("commit","ok")
             \/ phase' = "unknown" /\ Report("commit","after")
             \/ phase' = "staged" /\ Report("commit","before")
Withdraw == /\ phase = "staged" /\ phase' = "withdrawn"
            /\ UNCHANGED <<job, stopped>> /\ Report("withdraw","ok")
Resolve == /\ phase = "unknown" /\ phase' = "confirmed"
           /\ UNCHANGED <<job, stopped>> /\ Report("resolve","ok")
RejectAbort == /\ phase \in {"unknown","confirmed"}
               /\ UNCHANGED vars /\ Report("rejectAbort","ok")
Partial == /\ phase = "confirmed" /\ UNCHANGED vars /\ Report("partial","ok")
Publish == /\ phase = "confirmed" /\ phase' = "published"
           /\ job' = IF job = "deferred" THEN "retry" ELSE job
           /\ UNCHANGED stopped /\ Report("publish","ok")
Stop == /\ phase \in {"confirmed","published"} /\ ~stopped /\ stopped' = TRUE
        /\ UNCHANGED <<phase,job>> /\ Report("stop","ok")
Exit == /\ phase \in {"confirmed","published"} /\ job \in {"running","retry"}
        /\ job' = IF job = "running" THEN "waiting" ELSE "done"
        /\ UNCHANGED <<phase, stopped>> /\ Report("exit7","ok")
Deadline == /\ job = "waiting" /\ job' = IF Published THEN "retry" ELSE "deferred"
            /\ UNCHANGED <<phase, stopped>> /\ Report("deadline","ok")
Late == /\ Finished /\ UNCHANGED vars /\ Report("late","ok")
Read == UNCHANGED vars /\ Report("read","ok")

Next == Decide \/ Withdraw \/ Resolve \/ RejectAbort \/ Partial \/ Publish \/ Stop
        \/ Exit \/ Deadline \/ Late \/ Read
Spec == Init /\ [][Next]_vars /\ WF_vars(Resolve) /\ WF_vars(Publish) /\ WF_vars(Deadline)
Safe == /\ (~Published => (View.first # "running" /\ View.second # "running"))
        /\ (job \in {"retry","done"} => Published)
        /\ (phase = "withdrawn" => ~View.created)
        /\ (View.terminal => job \notin {"waiting","deferred","retry"})
Progress == /\ (phase \in {"unknown","confirmed"} ~> Published)
            /\ (job \in {"waiting","deferred"} ~> (job = "retry"))
=======================================================================
