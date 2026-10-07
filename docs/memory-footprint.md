# RamCleaner allocation retention

The native sampler previously allocated a zeroed `rc_process` array sized for every
system PID on each scan, although it retained only readable processes. Each record
contains two 4 KiB path buffers. Changing PID counts produced differently sized
multi-megabyte allocations that accumulated in malloc's cache after being freed.

The sampler now starts with space for 32 records, doubles capacity when necessary,
and initializes only records it fills. This keeps allocation sizes stable and also
applies to the read-only inventory across users.

A focused release-mode benchmark on the development Mac ran 64 scans with a
simulated changing system PID count. It inspects only its own process and exercises
result-buffer growth with 1, 33, and 65 records. Physical footprint at the end fell
from 15.6 MiB before the change to about 1.5–2.0 MiB afterward. This isolates sampling
overhead; it is not the complete GUI app footprint or a guaranteed memory cap.

Reproduce the benchmark:

```sh
clang -O2 -Wall -Wextra -I Sources/CMemory/include \
  -Dproc_listpids=profile_listpids \
  Sources/CMemory/CMemory.c scripts/profile-process-sampling.c \
  -lproc -o /tmp/ramcleaner-sampling-profile
/tmp/ramcleaner-sampling-profile
```

Use `RamCleaner --memory-profile` to check the full GUI app, panel release, and
continued background monitoring. Framework caches and graphics allocations make
these readings vary between runs.
