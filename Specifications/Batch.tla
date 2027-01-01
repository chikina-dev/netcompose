------------------ MODULE Batch -------------------
EXTENDS TLC, Json, Sequences
ASSUME TLCSet(1, <<>>)
Capture(label, src, dst) ==
    TLCSet(1, Append(TLCGet(1), [action |-> label.action, outcome |-> label.outcome,
                                source |-> src, target |-> dst]))
Seal(model) ==
    JsonSerialize("graph.json", [model |-> model, version |-> 2,
        nodeCount |-> TLCGet("distinct"), generated |-> TLCGet("generated"),
        workers |-> TLCGet("all")[1]])
=====================================================
