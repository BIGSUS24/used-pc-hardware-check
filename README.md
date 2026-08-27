# Used-PC Hardware Check

Verify a second-hand PC before you hand over money. Run it on the seller's
machine, get one JSON file, paste that to an LLM and ask whether the machine is
what the listing claimed.

Nothing is installed. Nothing is written to the seller's drives. Runs from a USB
stick and leaves no trace.

## Use it

```
1. Copy this whole folder to a USB stick
2. On the seller's PC, double-click  RUN-ME.bat
3. Click Yes on the UAC prompt        <- this is what gets the drive's real age
4. Type what the seller claims the PC is
5. Type the room temperature in C     (25 is fine)
6. Press 1 for Quick (~5 min) or 2 for Full (~25 min)
7. Send the newest .json in reports\ to an LLM
```

Requires nothing but Windows. No Python, no .NET install, no runtime. It is
PowerShell, which ships with every Windows since 7.

If you only have the script and not the tool binaries, run this once first:

```powershell
powershell -ExecutionPolicy Bypass -File Get-Tools.ps1
```

## The idea

A seller's claim is worth nothing, and so is anything the OS *reports* about
itself — a CPU brand string and a GPU name in the registry are both trivially
editable. So evidence is graded, and only some grades can convict:

| Class | What it is | Weight |
|---|---|---|
| **T** — testimony | WMI strings, registry names, VBIOS name | zero |
| **Q** — quantised | core count, cache bytes, VRAM bytes, SM count | can prove fraud |
| **C** — continuous | throughputs, FPS, MB/s | never alone |
| **H** — hardware counters | SMART hours, panel EDID year, battery mWh | strongest |

The point of Class H is that nobody bothers to forge it. On the machine this was
developed against, the evidence spread was:

```
panel EDID 2018              8.0 yr   <- hardest
drive power-on 43,121 h      4.9 yr powered
C:\ created                  4.3 yr
Windows install date         2.6 yr
oldest event log             0.3 yr   <- softest, wrong by 24x
```

The owner said seven years. The panel agreed. The event log was off by a factor
of twenty-four. That gap is the whole reason this exists.

## What it measures

- **Real L3 cache size**, by timing a dependent pointer-chase over a Sattolo
  permutation — prefetch-proof and JIT-proof. The latency cliff *is* the cache
  size, whatever the CPU name claims.
- **GPU compute against paper spec.** `units = FLOPS / (lanes x 2 x clock)`.
  A card reporting 98.6% of its theoretical figure has all its shaders.
- **VRAM integrity and true capacity** (memtest_vulkan), because a rebadged card
  with 4GB soldered where 8GB is claimed fails immediately.
- **CPU correctness under load**, not just speed — y-cruncher's
  `Spot Check: Good through 500,000,000`. An unstable or degraded chip fails
  that while still posting a normal benchmark score.
- **GPU render FPS and sustained temperature** (FurMark), plus an artifact scan
  for the visual corruption a mining-damaged card shows.
- **Drive odometer and SMART attributes** for every physical drive.
- **Storage speed per physical drive**, at the raw device level when elevated.
- Crash history, WHEA errors, corporate enrolment, BitLocker, battery wear.

## What it does not measure, and says so

The report ends with a `coverage` section that lists every question and whether
there is actual evidence for it. A check that did not run is reported as
UNKNOWN, never as a pass:

```
CPU temperature          NO - elevated, but the sensor library exposes no CPU
                              temperature for this CPU. Read it from the BIOS.
PSU behaviour under load NO - not measurable in software. Photograph the label.
physical condition       NO - software cannot see dust, bulging capacitors or
                              burnt connectors. Look inside.
```

Missing tools are separated into *not downloaded* (fixable) versus
*unobtainable* (OCCT, 3DMark, Cinebench — paid CLI or account-gated), each with
the reason, so twenty empty slots do not read as twenty untested gaps.

## Design notes worth keeping

**It refuses to benchmark a busy machine.** Background load, a pending reboot,
battery power, or a genuinely-active Windows Update abort the performance tests
rather than return numbers that are quietly 30% low. Both gates measure
*activity* rather than presence, because `TiWorker.exe` lingers idle for ten
minutes after any servicing operation and gating on its existence refused to run
on a machine burning 0.00s of CPU. The CPU gate takes the median of five samples
after one instantaneous read was observed swinging 6.5% to 42.9% inside six
seconds.

**Never parses tool output.** Raw stdout is captured verbatim and the LLM is the
parser. A parser that silently mis-reads a number is worse than no parser.

**`expected_marker_found`** distinguishes "ran and worked" from "opened a modal
dialog and got killed" — the failure mode that otherwise looks like success.

**Bundled binaries are not trusted blindly.** FurMark's portable zip ships
`_scores.csv` pre-populated with the vendor's own RTX 5070 results; collected
unfiltered that reports someone else's GPU as the seller's. It is deleted before
every run.

## Third-party tools

Fetched by `Get-Tools.ps1`, not committed here. Licences belong to their authors:
memtest_vulkan, vkpeak, clpeak, smartmontools (GPL), diskspd (MIT), 7-Zip
(LGPL), zstd (BSD), PresentMon (MIT), y-cruncher (freeware, mirroring
permitted), FurMark (free for any use), CPU-Z, LibreHardwareMonitor (MPL).

## Licence

The collector script is MIT. The third-party tools it runs are not covered by
that and keep their own terms.
