# openstep-drivers

DriverKit drivers for OPENSTEP 4.2, two of them for NEXTSTEP 3.3 too, written against emulators (86Box, QEMU, lemu).

| Directory | Platform | What |
|---|---|---|
| [`MatroxMGA2164W`](MatroxMGA2164W/) | x86 | Matrox Millennium II display driver with MTRR write combining |
| [`SunHme`](SunHme/) | SPARC | SunSwift SBus HME (`SUNW,hme`) network driver |
| [`SunEhci`](SunEhci/) | SPARC | SBus USB 2.0 card of the emulator lemu: disks and a wheel mouse, also for NEXTSTEP 3.3 |
| [`SCSAController`](SCSAController/) | SPARC | Replacement for NeXT's SCSI driver that does not hang on fast emulated disks, also for NEXTSTEP 3.3 |

Each directory has `src/` (the source), `prebuilt/` (a built bundle, or the one file to replace) and a README with install steps.
