// Isolate allocator retention as the system PID count changes, without starting
// workloads or signaling processes. Only this process is actually inspected.
// Compile CMemory.c with -Dproc_listpids=profile_listpids and link this file.
#include "CMemory.h"
#include <assert.h>
#include <libproc.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int system_count = 320;
static int readable_count = 1;

int profile_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffer_size) {
    (void)type;
    (void)typeinfo;
    int bytes = system_count * (int)sizeof(pid_t);
    if (!buffer) return bytes;
    assert(buffer_size >= bytes);
    memset(buffer, 0, bytes);
    pid_t *pids = buffer;
    // Repeat a readable PID to exercise result-buffer growth deterministically.
    for (int i = 0; i < readable_count; i++) pids[i] = getpid();
    return bytes;
}

int main(void) {
    rc_self_usage before, after, peak;
    assert(rc_read_self_usage(&before));
    peak = before;
    for (int scan = 0; scan < 64; scan++) {
        system_count = 320 + scan * 3;
        readable_count = scan < 32 ? 1 : (scan < 48 ? 33 : 65);
        size_t count = 0;
        rc_process *samples = rc_read_processes(&count);
        assert(samples && count == (size_t)readable_count);
        for (size_t i = 0; i < count; i++) {
            assert(samples[i].pid == getpid());
            assert(samples[i].start_seconds > 0);
            assert(samples[i].path[0] != '\0');
            assert(samples[i].port_count <= 16);
        }
        rc_free_processes(samples);
        assert(rc_read_self_usage(&after));
        if (after.footprint > peak.footprint) peak = after;
    }
    printf("{\"scans\":64,\"initialFootprintBytes\":%llu,"
           "\"finalFootprintBytes\":%llu,\"peakFootprintBytes\":%llu}\n",
           (unsigned long long)before.footprint, (unsigned long long)after.footprint,
           (unsigned long long)peak.footprint);
    return 0;
}
