# SCSAController: SPARC SCSI without the hang on fast disks

Replacement for NeXT's driver of the same name in NEXTSTEP 3.3 and OPENSTEP 4.2 for SPARC.
With it, the emulator lemu no longer has to delay the disk interrupts of these systems.
The kernel stays as it is.

* `prebuilt/` the built driver, one for each system
* `src/` the source, and `build.sh`, which builds it on either system

## The bug

`SCSAController` sits between DriverKit's disks and the kernel's `esp` driver. The SCSI
interrupt calls it when a command is done, and NeXT's version then takes an NXConditionLock,
which is a lock for threads. If the disk's thread is inside that lock at that moment, the
interrupt waits for it for ever and the system hangs. A real disk takes milliseconds to
answer, so this did not show; an emulated one answers at once.

lemu's option `-global sysbus-esp.irq-latency-us=250` hides the bug by holding back each
interrupt, which makes many small reads and writes slow.

Here the interrupt only sets a flag and wakes the thread. One more fix: NeXT's driver kept its
lock after it refused an unknown SCSI command group, which stopped all later commands.

## Install in the guest (as root)

Keep the delay in the emulator's options until the new driver is in: NeXT's driver hangs
without it. Use the file for your system, `NEXTSTEP-3.3` or `OPENSTEP-4.2`; they are not
interchangeable. Make the copy of NeXT's driver only the first time.

    cd /private/Drivers/sparc/SCSAController.config
    cp -p SCSAController_reloc SCSAController_reloc.next
    cp /path/to/prebuilt/OPENSTEP-4.2/SCSAController_reloc .

Shut down, take `irq-latency-us` out of the emulator's options or set it to 0, and start
again. The driver works with the delay too.

To go back, put the delay in again first, then

    cd /private/Drivers/sparc/SCSAController.config
    cp SCSAController_reloc.next SCSAController_reloc

and restart. The installation CDs have NeXT's driver, so they still need the delay.

## Speed

OPENSTEP 4.2 in lemu, SS-20 with one processor:

| | NeXT's driver, 250 µs | This one, no delay |
|---|---|---|
| 1500 reads of 8 KB | 2.2 s | 0.4 s |
| 4000 reads of 1 KB | 5.4 s | 0.7 s |
| Unpack the source of make | 4.1 s | 0.9 s |
| Copy that source | 2.6 s | 0.5 s |

## Build

    cd src; sh build.sh

On NEXTSTEP 3.3 this needs the Developer software. The result is `SCSAController_reloc` in the
current directory.

## Limits

* Verified only in lemu, on an SS-20: NEXTSTEP 3.3 with one processor, OPENSTEP 4.2 with one,
  and with four on an experimental kernel. Not tried on real hardware.
* Disks and CDs are tested, tapes are not.
* One command at a time, as in NeXT's driver.
