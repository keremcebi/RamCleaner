# Activity Monitor memory comparison

Investigation on the development Mac (8 GiB RAM, 16 KiB VM pages) reproduced a persistent total-memory discrepancy. A live Activity Monitor accessibility read showed **7.15 GB** used. A nearby kernel sample gave:

| Calculation | Used memory |
| --- | ---: |
| Previous: anonymous + wired + compressor − purgeable | 6.549 GiB |
| Updated: installed − truly free − cached | 7.151 GiB |
| Physical RAM not represented by the previous page sum | 0.602 GiB |

The updated accounting retains physical RAM missing from the sum of the pageable VM categories. It uses public Mach VM counters and `hw.memsize`; it does not use Activity Monitor's private `libsysmon` API.

```text
cached = (external_page_count + purgeable_count) × page_size
truly_free = max(free_count − speculative_count, 0) × page_size
used = max(installed_ram − cached − truly_free, 0)
```

Speculative pages are already counted in both `free_count` and file-backed memory. Subtracting them from free avoids subtracting the same reusable pages twice. Purgeable anonymous pages also belong to the reusable cache. The calculation clamps inconsistent counters to installed RAM and prevents unsigned underflow.

Process readings continue to use `proc_pid_rusage`'s `ri_phys_footprint`, falling back to resident size only when unavailable. All inspected live processes successfully returned footprint. For example, Java PID 76474 reported approximately 0.7863 GiB, which is 805.2 MiB, matching Activity Monitor's 805.2 MB display. The renderer footprint varied considerably between samples, so independently refreshed interfaces can still disagree momentarily.

Both interfaces use binary memory units labeled GB/MB. RamCleaner previously rounded GB to one decimal and MB to whole numbers. It now uses two decimals for GB and one for MB. System used memory remains an estimate: VM counters and process lists are not an atomic snapshot, and Activity Monitor samples independently.

Regression coverage exercises physical memory omitted from the old formula, speculative-page overlap, purgeable cache, inconsistent counters, and display precision.

## System-wide breakdown and process coverage

The Memory panel keeps its compact summary and exposes the full accounting behind **Memory details**. The breakdown uses categories sampled from the same `host_statistics64` response:

```text
anonymous = max(internal_page_count − purgeable_count, 0) × page_size
wired = wire_count × page_size
compressed = compressor_page_count × page_size
boot_reserved = mach_memory_info[VM_KERN_COUNT_BOOT_STOLEN].size
other_physical = used − anonymous − wired − compressed − boot_reserved
```

Anonymous covers pageable private RAM across all users, including inaccessible system services. Wired and compressor pages are separate physical categories, not extra amounts to add to process footprints. Purgeable pages are excluded from anonymous because they already belong to reusable cache. The values are kept in bytes; the details view uses the existing GB/MB rounding and exposes sampled bytes in each value's tooltip and `--snapshot` JSON.

**Boot reserved** is directly measured with the public `mach_memory_info` API, using the named `VM_KERN_COUNT_BOOT_STOLEN` counter in its unprivileged, redacted report. It is sampled once per launch because boot allocations are static. On this Mac it reports **624,492,544 bytes (595.6 MiB)**, accounting for most of the physical memory missing from the old anonymous + wired + compressor sum. The counter is independent of process-read permissions. If the counter is unavailable, it stays unavailable and the remainder still includes those bytes. See [Apple's API declaration](https://developer.apple.com/documentation/kernel/1502832-mach_memory_info) and the [XNU implementation](https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/vm/vm_resident.c).

**Other physical is a calculated difference, not a directly measured owner/category.** It must not be described as precisely measured kernel, GPU, driver, or reserved memory. If the measured counters exceed the used estimate, the panel shows a negative **Counter difference** instead of changing measured values or inventing an allocation. macOS does not expose a complete public ownership breakdown for every installed physical page. This limitation follows from the public [VM counter definitions](https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/mach/vm_statistics.h) and their [implementation](https://github.com/apple-oss-distributions/xnu/blob/main/osfmk/kern/host.c), and is visible in the live comparison above.

The process chart now attempts read-only memory sampling across all UIDs. Readable processes belonging to root or other accounts appear in **System services**, with clickable per-process details. The chart shows its own footprint total; listed/readable process counts, unreadable-or-exited count, and resident fallback count are available in **Memory details** and the chart tooltip. Unreadable processes never become zero-valued samples. There is no administrator escalation. A live read on this Mac returned 342 readable user processes and denied or missed 228 others; no other-UID processes were readable. Their RAM is still included by the global VM counters. Kernel allocations still do not become process samples. Global physical counters and process footprint charges are different accounting domains; they are intentionally not combined into an additive chart.

The cleanup, activity, app ownership, and historical per-process inventories remain restricted to the current UID. System-service memory samples are used only by the live chart and diagnostics, and have no stop action. Older archived snapshots omit the new anonymous/free/boot-reserved counters and decode with those measurements unavailable.
