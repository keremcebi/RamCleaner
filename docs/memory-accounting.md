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
