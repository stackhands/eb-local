Every directory walk frees its directory buffer, except one scan whose
arena already drops its buffer.
