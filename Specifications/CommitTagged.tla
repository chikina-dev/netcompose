------------------------- MODULE CommitTagged -------------------------
EXTENDS Naturals
VARIABLES fault, foreground, vm, timer, confirmed, launches
vars == <<fault, foreground, vm, timer, confirmed, launches>>
Active == vm \in {"first", "replacement"}
View == [launches |-> launches, pending |-> ~confirmed,
         applied |-> confirmed \/ (fault = "lostReply"), attached |-> Active,
         stopped |-> vm = "stopped", retryArmed |-> timer = "armed",
         published |-> confirmed /\ Active]
State == [fault |-> fault, foreground |-> foreground, vm |-> vm, timer |-> timer,
          confirmed |-> confirmed, launches |-> launches, view |-> View]

Emit(tag, src, dst) == TRUE
Report(name) == Emit(name, State, State')

Init == /\ fault \in {"undelivered", "lostReply"}
        /\ foreground \in BOOLEAN
        /\ vm = "first" /\ timer = "none" /\ confirmed = FALSE /\ launches = 1
        /\ Emit("launch", State, State)

Finish(v, t, c) ==
    LET retry == c /\ v = "exited" /\ t = "due"
    IN  /\ vm' = IF retry THEN "replacement" ELSE v
        /\ timer' = IF retry THEN "none" ELSE t
        /\ launches' = IF retry THEN launches + 1 ELSE launches
        /\ confirmed' = c
        /\ UNCHANGED <<fault, foreground>>

Stop(c) == Finish("stopped", CASE timer = "armed" -> "cancelled"
                              [] timer = "due" -> "none"
                              [] OTHER -> timer, c)

exitGuest == vm = "first" /\ Finish("exited", "armed", confirmed) /\ Report("exitGuest")
deliverDeadline ==
    /\ timer \in {"armed", "cancelled"}
    /\ Finish(vm, IF timer = "armed" THEN "due" ELSE "none", confirmed)
    /\ Report("deliverDeadline")
confirm == /\ ~confirmed
           /\ IF foreground THEN Stop(TRUE) ELSE Finish(vm, timer, TRUE)
           /\ Report("confirm")
stop == Stop(confirmed) /\ Report("stop")
repeatDecision == confirmed /\ UNCHANGED vars /\ Report("repeatDecision")
loseReply == ~confirmed /\ UNCHANGED vars /\ Report("loseReply")
staleDetach == vm # "first" /\ UNCHANGED vars /\ Report("staleDetach")
inspect == UNCHANGED vars /\ Report("inspect")

Next == exitGuest \/ deliverDeadline \/ confirm \/ stop
        \/ repeatDecision \/ loseReply \/ staleDetach \/ inspect
Spec == Init /\ [][Next]_vars /\ WF_vars(confirm) /\ WF_vars(deliverDeadline)
Safe == /\ launches \in 1..2
        /\ (launches = 2 => confirmed /\ ~foreground)
        /\ (foreground /\ confirmed => vm = "stopped")
Progress == <>confirmed /\ (vm = "exited" ~> vm \in {"stopped", "replacement"})
=================================================================
