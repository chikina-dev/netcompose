--------------------- MODULE DependencyBatch -------------------------
EXTENDS Dependency, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Dependency")
=====================================================================
