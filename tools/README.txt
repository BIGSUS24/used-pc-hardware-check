Drop tool exes anywhere in this folder (subfolders fine - the script searches
recursively). Whatever is here gets run. Whatever is missing is skipped and
recorded in the JSON as "not_present". Nothing is required.

RUN AS ADMINISTRATOR or you lose: SMART data (the best age evidence there is),
CPU temperature, Secure Boot state, TPM, BitLocker status, and raw-device disk
tests. Roughly 85% of the report survives without admin, but not the best parts.


=============================================================================
TIER 1 - GET THESE FIVE. Free, open source, portable, real CLI.
=============================================================================

memtest_vulkan            VRAM bit-error test AND real-capacity proof.
                          NVIDIA / AMD / Intel. No admin. No install.
                          https://github.com/GpuZelenograd/memtest_vulkan
                          -> memtest_vulkan.exe

vkpeak                    THE tool that closes the GPU-spoofing gap. Measures
                          actual fp32 throughput and memory bandwidth, so:
                            units = FLOPS / (lanes x 2 x measured_clock)
                          GPU-Z only reports what the driver claims; this is
                          physics. Also reveals real bus width, which is
                          physical traces and cannot be flashed.
                          https://github.com/nihui/vkpeak
                          -> vkpeak.exe

GravityMark               Free 3DMark replacement, full CLI automation.
                          D3D12 + Vulkan + ray tracing + mesh shaders.
                          https://gravitymark.tellusim.com/
                          -> GravityMark.exe

smartmontools (smartctl)  Full NVMe SMART log as JSON. Gives fields Windows
                          will not: data units written, percentage used,
                          media errors, and minutes spent above the warning
                          temperature (a lifetime thermal-abuse odometer).
                          GPL. NEEDS ADMIN.
                          https://github.com/smartmontools/smartmontools/releases
                          -> smartctl.exe

LibreHardwareMonitorLib   The ONLY free scriptable route to CPU package
                          temperature and CPU package power. Ships its own
                          signed driver. MIT licensed - just the DLL, no app.
                          Take the net472 zip (works with PowerShell 5.1).
                          NEEDS ADMIN.
                          https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases
                          -> LibreHardwareMonitorLib.dll
                          (also run: Unblock-File on it, or Add-Type refuses)


=============================================================================
TIER 2 - worth having.
=============================================================================

y-cruncher      y-cruncher.exe   CPU + RAM stress with self-checking math.
                                 Replaces TestMem5 and OCCT memory, both of
                                 which cannot be scripted. Bounded via -TL:.
                                 https://www.numberworld.org/y-cruncher/
DiskSpd         diskspd.exe      MIT. Storage benchmark, read-only here.
                                 https://github.com/microsoft/diskspd/releases
clpeak          clpeak.exe       Second opinion on vkpeak's numbers. Writes
                                 JSON. https://github.com/krrishnarraj/clpeak
7-Zip extra     7za.exe          "7z b" -> MIPS, big public reference base.
zstd            zstd.exe         Compression throughput. BSD.
CPU-Z           cpuz.exe         -txt report has the full SPD dump: XMP
                                 profiles AND the actual running timings.
                                 Nothing else gives you timings.
GPU-Z           GPU-Z.exe        VBIOS version, "BIOS modified?" flag,
                                 ReBAR state, and memory VENDOR (Samsung /
                                 Hynix / Micron - a mining-card tell).
Cinebench       Cinebench.exe    The score buyers recognise. ~1GB.
                                 WARNING: shows a EULA dialog on first run.
                                 Accept it once on YOUR machine first or it
                                 hangs on the seller's PC.
FurMark 2       furmark.exe       Thermal soak + an artifact scanner that
                                 detects visual corruption automatically.
                                 Also --furmark-vram-test-gb forces an
                                 allocation of a chosen size = a second
                                 independent VRAM capacity witness.
CrystalDiskInfo DiskInfo64.exe   Better vendor attribute names than smartctl
                                 for some SSD controllers. Also shows if a
                                 drive negotiated down to SATA-II.


=============================================================================
DO NOT BOTHER - verified unusable from a script
=============================================================================

OCCT            CLI and CSV/JSON export are ENTERPRISE-LICENSE ONLY. The free
                build is GUI-only with a 1-hour cap and writes PNG graphs. It
                will launch, ignore every argument, sit at its main window and
                be killed at the timeout - looking like it "ran".
3DMark          Paid, and 3DMarkCmd.exe ships only with the Enterprise
                edition. 10-20GB installed. GravityMark does the job free.
Superposition   Unigine CLI is a separate exe shipped only in Pro.
/ Heaven
TestMem5        No CLI exists at all - the test needs a GUI click on Run.
                Its configs are also silently ignored unless CRLF.
                Use y-cruncher stress instead.
Novabench       CLI is a paid tier with no published arguments.
HWiNFO          All report/logging switches are Pro-only. LibreHardwareMonitor
                gives the same sensors, free, from a DLL.
UserBenchmark   Discredited methodology, banned on most hardware forums.
MemTest86       Needs a reboot from USB and hours to mean anything.


=============================================================================
NEEDS NO DOWNLOAD - the script already uses these
=============================================================================

nvidia-smi      Ships with the NVIDIA driver. Found automatically.
                NOTE: there is no consumer-Radeon equivalent on Windows.
                On AMD/Intel the script falls back to PCIe DEVPKEYs, GPU-Z
                and LibreHardwareMonitor.
dxdiag          Built into Windows. Full adapter + monitor + problem-device
                dump via /x.
winsat          Built into Windows. Memory bandwidth in GB/s. Needs admin.


=============================================================================
NOTES
=============================================================================

- The script does NOT parse tool output. It captures raw text into the JSON.
  Paste the JSON to Claude and Claude reads it. A tool changing its output
  format therefore cannot break anything.

- Every tool run records `expected_marker_found`. If that is false, the tool
  launched but did not do its job - usually a modal dialog. This is the field
  that distinguishes a real result from a silent failure, because exit codes
  cannot.

- Some CLI arguments still vary by version. If a tool comes back with status
  "produced_no_output" or "FAILED_hung_probably_modal_dialog", check the
  `window_title_if_stalled` and `stderr_raw` fields in the JSON.

- To verify the harness can actually detect a fault, run memtest_vulkan once
  on YOUR machine with MEMTEST_VULKAN_EMULATE_WRITE_BUG_ITERATION=3 set. It
  injects a fake error. If the JSON captures it, the pipeline works.
