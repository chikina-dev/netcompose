---------------- MODULE RestartBatch ----------------
EXTENDS Restart, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Restart")
=====================================================
