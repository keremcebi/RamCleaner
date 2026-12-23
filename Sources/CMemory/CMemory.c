#include "CMemory.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <sys/sysctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <errno.h>
#include <signal.h>
#include <sys/proc.h>

typedef struct {
    struct proc_fdinfo *entries;
    int capacity;
} fd_scratch;

// XNU's PROC_PIDCOALITIONINFO (20) ABI, omitted from the public SDK headers.
// https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/proc_info_private.h
// Resource coalition is index 0; index 1 is jetsam, followed by three reserved words.
static uint64_t resource_coalition_id(pid_t pid) {
    uint64_t info[5] = {0};
    return proc_pidinfo(pid, 20, 0, info, sizeof(info)) == sizeof(info) ? info[0] : 0;
}

static void read_local_ports(rc_process *entry, fd_scratch *scratch) {
    int bytes = proc_pidinfo(entry->pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0 || bytes > 4 * 1024 * 1024) return;
    bytes += 16 * sizeof(struct proc_fdinfo);
    if (bytes > scratch->capacity) {
        int capacity = scratch->capacity > 0 ? scratch->capacity : 4096;
        while (capacity < bytes) capacity *= 2;
        struct proc_fdinfo *grown = realloc(scratch->entries, capacity);
        if (!grown) return;
        scratch->entries = grown;
        scratch->capacity = capacity;
    }
    struct proc_fdinfo *fds = scratch->entries;
    int actual = proc_pidinfo(entry->pid, PROC_PIDLISTFDS, 0, fds, bytes);
    for (int i = 0; i < actual / (int)sizeof(*fds); i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        struct socket_fdinfo socket = {0};
        if (proc_pidfdinfo(entry->pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) != sizeof(socket)) continue;
        if (socket.psi.soi_kind != SOCKINFO_TCP || socket.psi.soi_proto.pri_tcp.tcpsi_state != TSI_S_LISTEN) continue;
        const struct in_sockinfo *info = &socket.psi.soi_proto.pri_tcp.tcpsi_ini;
        int local = 0;
        if (socket.psi.soi_family == AF_INET) {
            uint32_t address = ntohl(info->insi_laddr.ina_46.i46a_addr4.s_addr);
            local = address == 0 || (address >> 24) == 127;
        } else if (socket.psi.soi_family == AF_INET6) {
            const struct in6_addr *address = &info->insi_laddr.ina_6;
            local = IN6_IS_ADDR_UNSPECIFIED(address) || IN6_IS_ADDR_LOOPBACK(address);
        }
        uint16_t port = ntohs((uint16_t)info->insi_lport);
        if (!local || !port) continue;
        int duplicate = 0;
        for (int j = 0; j < entry->port_count; j++) if (entry->ports[j] == port) duplicate = 1;
        if (duplicate) continue;
        if (entry->port_count < 16) entry->ports[entry->port_count++] = port;
        else entry->ports_truncated = 1;
    }
}

static void read_project(rc_process *entry) {
    struct proc_vnodepathinfo info = {0};
    if (proc_pidinfo(entry->pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info)) return;
    const char *path = info.pvi_cdir.vip_path;
    strncpy(entry->working_directory, path, sizeof(entry->working_directory) - 1);
    const char *last = strrchr(path, '/');
    if (last && last[1]) strncpy(entry->project, last + 1, sizeof(entry->project) - 1);
}

void rc_set_memory_usage(rc_memory *result, uint64_t page_size, uint64_t free_pages,
                         uint64_t speculative_pages, uint64_t external_pages,
                         uint64_t purgeable_pages) {
    result->used = result->cached = result->free = 0;
    if (!page_size) return;
    uint64_t max_pages = result->total / page_size;
    uint64_t cached_pages = external_pages < max_pages ? external_pages : max_pages;
    uint64_t remaining_pages = max_pages - cached_pages;
    cached_pages += purgeable_pages < remaining_pages ? purgeable_pages : remaining_pages;
    result->cached = cached_pages * page_size;
    // Speculative pages are already in free_count and external_page_count.
    uint64_t truly_free_pages = free_pages > speculative_pages ? free_pages - speculative_pages : 0;
    if (truly_free_pages > max_pages) truly_free_pages = max_pages;
    uint64_t free_bytes = truly_free_pages * page_size;
    result->free = free_bytes;
    uint64_t unavailable_bytes = result->total - result->cached;
    // Subtract reusable memory from installed RAM rather than summing pageable categories,
    // which omit reserved/unaccounted physical memory on some Macs.
    result->used = unavailable_bytes > free_bytes ? unavailable_bytes - free_bytes : 0;
}

int rc_read_boot_reserved(uint64_t *bytes) {
    *bytes = 0;
    mach_zone_name_array_t names = NULL;
    mach_zone_info_array_t zones = NULL;
    mach_memory_info_array_t memory = NULL;
    mach_msg_type_number_t name_count = 0, zone_count = 0, memory_count = 0;
    mach_port_t host = mach_host_self();
    kern_return_t status = mach_memory_info(host, &names, &name_count, &zones, &zone_count,
                                            &memory, &memory_count);
    mach_port_deallocate(mach_task_self(), host);
    int found = 0;
    if (status == KERN_SUCCESS) {
        // XNU names this counter even in the unprivileged, redacted report.
        // https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/vm/vm_resident.c
        for (mach_msg_type_number_t i = 0; i < memory_count; i++) {
            if (strncmp(memory[i].name, "VM_KERN_COUNT_BOOT_STOLEN", sizeof(memory[i].name)) == 0) {
                *bytes = memory[i].size;
                found = 1;
                break;
            }
        }
    }
    if (names) vm_deallocate(mach_task_self(), (vm_address_t)names, name_count * sizeof(*names));
    if (zones) vm_deallocate(mach_task_self(), (vm_address_t)zones, zone_count * sizeof(*zones));
    if (memory) vm_deallocate(mach_task_self(), (vm_address_t)memory, memory_count * sizeof(*memory));
    return found;
}

int rc_read_memory(rc_memory *result) {
    memset(result, 0, sizeof(*result));
    size_t size = sizeof(result->total);
    if (sysctlbyname("hw.memsize", &result->total, &size, NULL, 0) != 0) return 0;
    vm_statistics64_data_t vm = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    vm_size_t page_size = 0;
    kern_return_t status = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
    kern_return_t page_status = host_page_size(host, &page_size);
    mach_port_deallocate(mach_task_self(), host);
    if (status != KERN_SUCCESS || page_status != KERN_SUCCESS) return 0;
    rc_set_memory_usage(result, page_size, vm.free_count, vm.speculative_count,
                        vm.external_page_count, vm.purgeable_count);
    result->compressed = (uint64_t)vm.compressor_page_count * page_size;
    result->wired = (uint64_t)vm.wire_count * page_size;
    result->anonymous = (uint64_t)(vm.internal_page_count > vm.purgeable_count
        ? vm.internal_page_count - vm.purgeable_count : 0) * page_size;
    struct xsw_usage swap = {0};
    size = sizeof(swap);
    if (sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0) {
        result->swap_used = swap.xsu_used;
        result->swap_available = 1;
    }
    size = sizeof(result->pressure);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &result->pressure, &size, NULL, 0) != 0)
        result->pressure = 0;
    return 1;
}

// proc_pid_rusage reports CPU time in Mach ticks: 125/3 ns each on Apple Silicon, 1 ns on Intel.
static uint64_t cpu_nanoseconds(const struct rusage_info_v2 *usage) {
    uint64_t ticks = usage->ri_user_time + usage->ri_system_time;
    mach_timebase_info_data_t timebase = {0};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) return ticks;
    return (uint64_t)((__uint128_t)ticks * timebase.numer / timebase.denom);
}

static rc_process *read_processes(size_t *count, int all_users, rc_process_coverage *coverage) {
    *count = 0;
    if (coverage) memset(coverage, 0, sizeof(*coverage));
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes <= 0) return NULL;
    // Allow room for processes launched between the size query and the read.
    int capacity = bytes + 256 * sizeof(pid_t);
    pid_t *pids = calloc(1, capacity);
    if (!pids) return NULL;
    int actual = proc_listpids(PROC_ALL_PIDS, 0, pids, capacity);
    if (actual <= 0) { free(pids); return NULL; }
    size_t pid_count = actual / sizeof(pid_t);
    // Most system PIDs are not owned by this user. Allocating a large, differently
    // sized zeroed array for every scan leaves freed buffers in malloc's cache.
    // Grow in fixed capacity classes only as readable processes are added.
    size_t result_capacity = 32;
    rc_process *results = malloc(result_capacity * sizeof(rc_process));
    if (!results) { free(pids); return NULL; }
    uid_t uid = getuid();
    // Reuse one FD buffer instead of populating allocator caches with hundreds of sizes.
    fd_scratch scratch = {0};
    for (size_t i = 0; i < pid_count; i++) {
        if (pids[i] <= 0) continue;
        if (coverage) coverage->listed++;
        struct proc_bsdinfo bsd = {0};
        if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) != sizeof(bsd)) {
            if (coverage) coverage->unreadable++;
            continue;
        }
        if (!all_users && bsd.pbi_uid != uid) continue;
        struct proc_taskinfo task = {0};
        if (proc_pidinfo(pids[i], PROC_PIDTASKINFO, 0, &task, sizeof(task)) != sizeof(task)) {
            if (coverage) coverage->unreadable++;
            continue;
        }
        if (*count == result_capacity) {
            size_t next_capacity = result_capacity * 2;
            rc_process *grown = realloc(results, next_capacity * sizeof(rc_process));
            if (!grown) {
                free(results);
                free(pids);
                free(scratch.entries);
                *count = 0;
                return NULL;
            }
            results = grown;
            result_capacity = next_capacity;
        }
        rc_process *entry = &results[(*count)++];
        memset(entry, 0, sizeof(*entry));
        entry->pid = pids[i];
        entry->parent_pid = bsd.pbi_ppid;
        entry->owner_uid = bsd.pbi_uid;
        if (bsd.pbi_uid == uid) entry->resource_coalition_id = resource_coalition_id(pids[i]);
        entry->resident_bytes = task.pti_resident_size;
        struct rusage_info_v2 usage = {0};
        if (proc_pid_rusage(pids[i], RUSAGE_INFO_V2, (rusage_info_t *)&usage) == 0) {
            entry->footprint_bytes = usage.ri_phys_footprint;
            entry->footprint_available = 1;
            entry->cpu_nanoseconds = cpu_nanoseconds(&usage);
            entry->disk_read_bytes = usage.ri_diskio_bytesread;
            entry->disk_written_bytes = usage.ri_diskio_byteswritten;
            entry->activity_available = 1;
        }
        entry->start_seconds = bsd.pbi_start_tvsec;
        entry->start_microseconds = bsd.pbi_start_tvusec;
        const char *name = bsd.pbi_name[0] ? bsd.pbi_name : bsd.pbi_comm;
        strncpy(entry->name, name, sizeof(entry->name) - 1);
        proc_pidpath(pids[i], entry->path, sizeof(entry->path));
        if (bsd.pbi_uid == uid) {
            read_local_ports(entry, &scratch);
            read_project(entry);
        }
    }
    free(pids);
    free(scratch.entries);
    return results;
}

rc_process *rc_read_processes(size_t *count) { return read_processes(count, 0, NULL); }

rc_process *rc_read_memory_processes(size_t *count, rc_process_coverage *coverage) {
    return read_processes(count, 1, coverage);
}

void rc_free_processes(rc_process *processes) { free(processes); }

int rc_check_process(int32_t pid, uint64_t seconds, uint64_t microseconds, const char *path) {
    if (pid <= 1 || pid == getpid() || !seconds || !path || !path[0]) return EPERM;
    struct proc_bsdinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return errno ? errno : ESRCH;
    if (info.pbi_uid != getuid()) return EPERM;
    if (info.pbi_start_tvsec != seconds || info.pbi_start_tvusec != microseconds) return ESRCH;
    if (info.pbi_status == SZOMB) return ESRCH;
    char current_path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    if (proc_pidpath(pid, current_path, sizeof(current_path)) <= 0 || strcmp(current_path, path) != 0) return ESRCH;
    return 0;
}

int rc_stop_process(int32_t pid, uint64_t seconds, uint64_t microseconds, const char *path, int force) {
    int status = rc_check_process(pid, seconds, microseconds, path);
    if (status != 0) return status;
    return kill(pid, force ? SIGKILL : SIGTERM) == 0 ? 0 : errno;
}

int rc_stop_localhost_process(int32_t pid, uint64_t seconds, uint64_t microseconds,
                             const char *path, const uint16_t *ports, size_t port_count, int force) {
    int status = rc_check_process(pid, seconds, microseconds, path);
    if (status != 0) return status;
    if (strncmp(path, "/System/", 8) == 0 || strncmp(path, "/usr/libexec/", 13) == 0) return EPERM;
    if (!ports || !port_count || port_count > 16) return EBUSY;
    rc_process current = {0};
    current.pid = pid;
    fd_scratch scratch = {0};
    read_local_ports(&current, &scratch);
    free(scratch.entries);
    for (size_t i = 0; i < port_count; i++) {
        for (int j = 0; j < current.port_count; j++) {
            if (ports[i] == current.ports[j])
                return rc_stop_process(pid, seconds, microseconds, path, force);
        }
    }
    return EBUSY;
}

int rc_inspect_process(int32_t pid, uint64_t seconds, uint64_t microseconds, const char *path,
                       char **arguments, size_t *arguments_size, char *cwd, size_t cwd_size) {
    *arguments = NULL;
    *arguments_size = 0;
    if (cwd_size) cwd[0] = 0;
    int status = rc_check_process(pid, seconds, microseconds, path);
    if (status) return status;
    struct proc_vnodepathinfo info = {0};
    if (cwd_size && proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) == sizeof(info)) {
        strlcpy(cwd, info.pvi_cdir.vip_path, cwd_size);
    }
    int argmax = 0;
    size_t argmax_size = sizeof(argmax);
    if (sysctlbyname("kern.argmax", &argmax, &argmax_size, NULL, 0) == 0 && argmax > 0 && argmax <= 1048576) {
        char *buffer = malloc(argmax);
        size_t size = argmax;
        int mib[] = { CTL_KERN, KERN_PROCARGS2, pid };
        if (buffer && sysctl(mib, 3, buffer, &size, NULL, 0) == 0 && size > sizeof(int)) {
            int argc = 0;
            memcpy(&argc, buffer, sizeof(argc));
            char *cursor = buffer + sizeof(int), *end = buffer + size;
            char *nul = memchr(cursor, 0, end - cursor);
            if (nul && argc > 0 && argc <= argmax) {
                // Layout follows Apple's sysctl_procargsx in bsd/kern/kern_sysctl.c:
                // executable path, NUL alignment, argc arguments, then environment.
                cursor = nul + 1;
                while (cursor < end && !*cursor) cursor++;
                char *start = cursor;
                int found = 0;
                while (cursor < end && found < argc) {
                    nul = memchr(cursor, 0, end - cursor);
                    if (!nul) break;
                    cursor = nul + 1;
                    found++;
                }
                if (found == argc) {
                    *arguments_size = cursor - start;
                    memmove(buffer, start, *arguments_size);
                    *arguments = buffer;
                    buffer = NULL;
                }
            }
        }
        free(buffer);
    }
    status = rc_check_process(pid, seconds, microseconds, path);
    if (status) {
        free(*arguments);
        *arguments = NULL;
        *arguments_size = 0;
        if (cwd_size) cwd[0] = 0;
    }
    return status;
}

int rc_read_self_usage(rc_self_usage *result) {
    struct rusage_info_v0 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V0, (rusage_info_t *)&usage) != 0) return 0;
    result->resident = usage.ri_resident_size;
    result->footprint = usage.ri_phys_footprint;
    return 1;
}

int rc_stop_idle_process(int32_t pid, uint64_t seconds, uint64_t microseconds,
                        const char *path, int force, uint64_t cpu, uint64_t read_bytes,
                        uint64_t written_bytes, uint64_t footprint) {
    struct rusage_info_v2 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0) return ESRCH;
    uint64_t current_cpu = cpu_nanoseconds(&usage);
    // 10 ms is 1% of a core for one second, the scan interval while the panel is open.
    if (current_cpu < cpu || current_cpu - cpu > 10000000 ||
        usage.ri_diskio_bytesread != read_bytes || usage.ri_diskio_byteswritten != written_bytes ||
        (usage.ri_phys_footprint > footprint && usage.ri_phys_footprint - footprint > 1048576)) return EBUSY;
    return rc_stop_process(pid, seconds, microseconds, path, force);
}

void rc_release_unused_allocations(void) {
    malloc_zone_pressure_relief(NULL, 0);
}

// Each GPU client names its process ("pid 123, Name") and lists its accumulated GPU time.
static int read_gpu_client(io_registry_entry_t client, pid_t *pid, uint64_t *nanoseconds) {
    CFTypeRef creator = IORegistryEntryCreateCFProperty(client, CFSTR("IOUserClientCreator"), NULL, 0);
    CFTypeRef usage = IORegistryEntryCreateCFProperty(client, CFSTR("AppUsage"), NULL, 0);
    char text[128] = {0};
    int found = creator && usage && CFGetTypeID(creator) == CFStringGetTypeID() &&
        CFGetTypeID(usage) == CFArrayGetTypeID() &&
        CFStringGetCString(creator, text, sizeof(text), kCFStringEncodingUTF8) && sscanf(text, "pid %d", pid) == 1;
    *nanoseconds = 0;
    for (CFIndex i = 0; found && i < CFArrayGetCount(usage); i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(usage, i);
        if (CFGetTypeID(item) != CFDictionaryGetTypeID()) continue;
        CFTypeRef time = CFDictionaryGetValue(item, CFSTR("accumulatedGPUTime"));
        int64_t value = 0;
        if (time && CFGetTypeID(time) == CFNumberGetTypeID() &&
            CFNumberGetValue(time, kCFNumberSInt64Type, &value) && value > 0) *nanoseconds += value;
    }
    if (creator) CFRelease(creator);
    if (usage) CFRelease(usage);
    return found;
}

int rc_read_gpu_nanoseconds(const int32_t *pids, size_t count, uint64_t *nanoseconds) {
    memset(nanoseconds, 0, count * sizeof(*nanoseconds));
    io_iterator_t accelerators = 0;
    if (IOServiceGetMatchingServices(0, IOServiceMatching("IOAccelerator"), &accelerators) != KERN_SUCCESS) return 0;
    int available = 0;
    io_registry_entry_t accelerator, client;
    while ((accelerator = IOIteratorNext(accelerators))) {
        io_iterator_t clients = 0;
        if (IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS) {
            while ((client = IOIteratorNext(clients))) {
                pid_t pid = 0;
                uint64_t value = 0;
                if (read_gpu_client(client, &pid, &value)) {
                    available = 1;
                    for (size_t i = 0; i < count; i++) if (pids[i] == pid) nanoseconds[i] += value;
                }
                IOObjectRelease(client);
            }
            IOObjectRelease(clients);
        }
        IOObjectRelease(accelerator);
    }
    IOObjectRelease(accelerators);
    return available;
}
