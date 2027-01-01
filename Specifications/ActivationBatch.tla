----------------------- MODULE ActivationBatch ------------------------
EXTENDS Activation, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Activation")
=======================================================================
