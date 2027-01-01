------------------------ MODULE AdmissionBatch ------------------------
EXTENDS Admission, Batch
Write(name, src, dst) == Capture(name, src, dst)
FinishExport == Seal("Admission")
=======================================================================
