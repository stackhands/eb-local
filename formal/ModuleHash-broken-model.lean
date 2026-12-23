def chunkLen : Nat := 65536

def moduleByteLimit : Nat := 16777216

def modelChunk : Nat := 65536

def modelLimit : Nat := 4

theorem model_is_smaller :
    modelChunk < chunkLen ∧ modelLimit < moduleByteLimit := by
  decide
