#ifndef CMEMORY_H
#define CMEMORY_H
#include <stdint.h>
#include <stddef.h>

typedef struct {
    uint64_t total;
    uint64_t used;
    uint64_t compressed;
    uint64_t wired;
    uint64_t cached;
    uint64_t anonymous; // Pageable anonymous RAM, excluding reusable purgeable pages.
    uint64_t free; // Truly free RAM, excluding speculative file cache.
    uint64_t swap_used;
    int swap_available;
    int pressure; // Kernel values: 1 normal, 2 warning, 4 critical; 0 unavailable.
} rc_memory;

typedef struct {
    int32_t pid;
    int32_t parent_pid;
    uint32_t owner_uid;
    uint64_t resource_coalition_id; // Zero when unavailable.
    uint64_t resident_bytes;
    uint64_t footprint_bytes;
    uint8_t footprint_available;
    uint64_t cpu_nanoseconds;
    uint64_t disk_read_bytes;
    uint64_t disk_written_bytes;
    uint8_t activity_available;
    uint64_t start_seconds;
    uint64_t start_microseconds;
    uint16_t ports[16];
    uint8_t port_count;
    uint8_t ports_truncated;
    char project[128];
    char name[64];
    char path[4096];
    char working_directory[4096];
} rc_process;

int rc_read_memory(rc_memory *result);
// Boot carveout bytes reported by mach_memory_info, independently of process permissions.
int rc_read_boot_reserved(uint64_t *bytes);
// Sets used/cached from VM counters and result->total. Free includes speculative pages.
void rc_set_memory_usage(rc_memory *result, uint64_t page_size, uint64_t free_pages,
                         uint64_t speculative_pages, uint64_t external_pages,
                         uint64_t purgeable_pages);
// Returns a heap allocation to release with rc_free_processes. Only the current UID is sampled.
rc_process *rc_read_processes(size_t *count);
typedef struct {
    size_t listed;
    size_t unreadable; // Includes processes exiting during the scan.
} rc_process_coverage;
// Read-only memory inventory across UIDs. Ports/cwd are collected only for our UID.
rc_process *rc_read_memory_processes(size_t *count, rc_process_coverage *coverage);
void rc_free_processes(rc_process *processes);
// On-demand inspection of one exact process. Arguments exclude its environment.
// Caller frees *arguments with free(); metadata can be unavailable independently.
int rc_inspect_process(int32_t pid, uint64_t seconds, uint64_t microseconds, const char *path,
                       char **arguments, size_t *arguments_size, char *cwd, size_t cwd_size);
// Returns 0 while this exact process is alive, ESRCH after exit/identity change, or an errno.
int rc_check_process(int32_t pid, uint64_t start_seconds, uint64_t start_microseconds,
                     const char *path);
// Rechecks UID, start time, and executable before signaling one PID. Returns an errno value.
int rc_stop_process(int32_t pid, uint64_t start_seconds, uint64_t start_microseconds,
                    const char *path, int force);
// Additionally requires ownership of a sampled loopback/wildcard TCP listening port.
int rc_stop_localhost_process(int32_t pid, uint64_t start_seconds, uint64_t start_microseconds,
                             const char *path, const uint16_t *ports, size_t port_count, int force);
// Additionally rejects resumed CPU/disk work or memory growth since the last assistant sample.
int rc_stop_idle_process(int32_t pid, uint64_t start_seconds, uint64_t start_microseconds,
                        const char *path, int force, uint64_t cpu, uint64_t read_bytes,
                        uint64_t written_bytes, uint64_t footprint);
// Accumulated GPU nanoseconds per PID, from the driver's unprivileged IORegistry counters.
// Returns 0 when this Mac's GPU driver does not publish them (Intel).
int rc_read_gpu_nanoseconds(const int32_t *pids, size_t count, uint64_t *nanoseconds);
typedef struct {
    uint64_t resident;
    uint64_t footprint;
} rc_self_usage;
int rc_read_self_usage(rc_self_usage *result);
// Returns unused allocator pages belonging to this process to the OS.
void rc_release_unused_allocations(void);
#endif
