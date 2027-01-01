----------------------- MODULE RecoveryBatch ------------------------
EXTENDS Recovery, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Recovery")
=======================================================================
