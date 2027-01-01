---------------- MODULE CommitBatch ----------------
EXTENDS CommitTagged, Batch
Write(name, src, dst) == Capture([action |-> name, outcome |-> "ok"], src, dst)
FinishExport == Seal("Commit")
=====================================================
