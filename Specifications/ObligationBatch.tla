----------------------- MODULE ObligationBatch -----------------------
EXTENDS Obligation, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Obligation")
======================================================================
