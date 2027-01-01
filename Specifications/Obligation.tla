------------------------- MODULE Obligation -------------------------
EXTENDS Naturals, FiniteSets

\* One accepted responsibility. Evidence survives the loss of a wakeup
\* or a process. A receiver may hold evidence before the sender learns
\* of the handoff, but only the current holder can execute.
VARIABLES outcome, evidence, accepted, active, wake, losses, effects
vars == <<outcome, evidence, accepted, active, wake, losses, effects>>
Open == outcome = "open"
Holder == IF accepted THEN "receiver" ELSE "sender"
Idle == active = {}

State == [outcome |-> outcome, sender |-> "sender" \in evidence,
          receiver |-> "receiver" \in evidence, accepted |-> accepted,
          runningSender |-> "sender" \in active, runningReceiver |-> "receiver" \in active,
          wake |-> wake, losses |-> losses, effects |-> effects]
Emit(label, src, dst) == TRUE
Label(a) == [action |-> a, outcome |-> "ok"]
Report(a) == Emit(Label(a), State, State')

Init == /\ outcome = "new" /\ evidence = {} /\ accepted = FALSE
        /\ Idle /\ wake = FALSE /\ losses = 0 /\ effects = 0
        /\ Emit(Label("begin"), State, State)

Accept == /\ outcome = "new"
          /\ outcome' = "open" /\ evidence' = {"sender"} /\ wake' = TRUE
          /\ UNCHANGED <<accepted, active, losses, effects>>
          /\ Report("accept")

Handoff == /\ Open /\ Idle /\ ~accepted
           /\ evidence' = evidence \cup {"receiver"} /\ accepted' = TRUE
           /\ UNCHANGED <<outcome, active, wake, losses, effects>>
           /\ Report("handoff")

ForgetSender == /\ Open /\ accepted /\ "sender" \in evidence
                /\ evidence' = evidence \ {"sender"}
                /\ UNCHANGED <<outcome, accepted, active, wake, losses, effects>>
                /\ Report("forgetSender")

\* Loss before execution or after a remote effect but before its receipt.
\* Bound interruptions so the environment eventually permits progress.
Interrupt == /\ Open /\ (wake \/ ~Idle) /\ losses < 2
             /\ active' = {} /\ wake' = FALSE /\ losses' = losses + 1
             /\ UNCHANGED <<outcome, evidence, accepted, effects>>
             /\ Report("interrupt")

Rescan == /\ Open /\ Idle /\ ~wake /\ Holder \in evidence
          /\ wake' = TRUE /\ UNCHANGED <<outcome, evidence, accepted, active, losses, effects>>
          /\ Report("rescan")

Start == /\ Open /\ Idle /\ wake /\ Holder \in evidence
         /\ active' = {Holder} /\ wake' = FALSE
         /\ UNCHANGED <<outcome, evidence, accepted, losses, effects>>
         /\ Report("start")

Apply == /\ Open /\ active = {Holder} /\ effects = 0
         /\ effects' = effects + 1
         /\ UNCHANGED <<outcome, evidence, accepted, active, wake, losses>>
         /\ Report("apply")

\* A lost reply is resolved by observation, without applying again.
Confirm == /\ Open /\ active = {Holder} /\ effects = 1
           /\ outcome' = "done" /\ evidence' = {} /\ active' = {}
           /\ UNCHANGED <<accepted, wake, losses, effects>>
           /\ Report("confirm")

Cancel == /\ Open /\ Idle /\ effects = 0
          /\ outcome' = "cancelled" /\ evidence' = {} /\ wake' = FALSE
          /\ UNCHANGED <<accepted, active, losses, effects>>
          /\ Report("cancel")

Read == UNCHANGED vars /\ Report("read")
Next == Accept \/ Handoff \/ ForgetSender \/ Interrupt \/ Rescan
        \/ Start \/ Apply \/ Confirm \/ Cancel \/ Read

Spec == Init /\ [][Next]_vars
        /\ WF_vars(Rescan) /\ WF_vars(Start) /\ WF_vars(Apply) /\ WF_vars(Confirm)

Exclusive == Cardinality(active) <= 1 /\ effects <= 1
Retained == Open => evidence # {} /\ Holder \in evidence
Transferred == (Open /\ "sender" \notin evidence) => accepted /\ "receiver" \in evidence
Authorized == active \subseteq evidence \cap {Holder}
Resolved == /\ (outcome = "done" => effects = 1)
            /\ (outcome = "cancelled" => effects = 0)
            /\ (~Open => Idle /\ ~wake /\ evidence = {})
Safe == Exclusive /\ Retained /\ Transferred /\ Authorized /\ Resolved
Progress == Open ~> (outcome \in {"done", "cancelled"})
=====================================================================
