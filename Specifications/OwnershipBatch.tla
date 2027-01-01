------------------------ MODULE OwnershipBatch ------------------------
EXTENDS Ownership, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Ownership")
=======================================================================
