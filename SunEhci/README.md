# SunEhci: USB 2.0 disks and a wheel mouse on SPARC

Driver for NEXTSTEP 3.3 and OPENSTEP 4.2 on SPARC, for a card that never existed: an SBus
USB 2.0 controller. The emulator lemu has one, `sun-ehci-sbus`.

* `prebuilt/` built bundles, one for each system
* `src/`, `build.sh` the source, and what builds it on either system
* `install.sh` installs a bundle, or removes the driver

## Emulator options

    -device sun-ehci-sbus,id=usb,slot=1 \
    -device usb-mouse,bus=usb.0 \
    -drive file=stick.img,if=none,id=st,format=raw -device usb-storage,bus=usb.0,drive=st

## Install in the guest (as root)

    sh install.sh prebuilt/NEXTSTEP-3.3/SunEhci.config      # or prebuilt/OPENSTEP-4.2
    shutdown -r now

This copies the bundle to `/usr/Devices`, makes `/dev/wheel`, and appends `SunEhci` to
"Active Drivers" in `/usr/Devices/System.config/Instance0.table`, of which it keeps a copy
in `Instance0.table.before-ehci`. `sh install.sh remove` and a restart undo it.

The log then shows

    ehci0: USB 2.0, 4 ports
    ehci0: port 1: disk 46f4:0001
    ehci0: port 2: mouse 0627:0001

## Disks

A USB disk is a SCSI disk to the system, `sd1` if there is one other. A new one needs a
label and a file system, which erases it:

    disk -i -l usbdisk /dev/rsd1a
    mkdir /usbd; mount /dev/sd1a /usbd

Unmount a disk before you unplug it. A disk that was there at the start can be unplugged
and plugged in again. For one that comes later the system needs a drive to put it in: set
"Empty Drives" in `/usr/Devices/SunEhci.config/Instance0.table` to the number of ports,
counted from port 1, that should be drives without a disk. Then the Workspace shows a disk
as it is plugged in. The start takes longer, because the system waits for each empty drive.

## Mouse

It works beside the Sun mouse, and can be plugged in at any time. The wheel is read from
`/dev/wheel`, in the format of the WheelMouse project, whose WheelMouse.app scrolls with it.
That runs on NEXTSTEP 3.3 for SPARC. For OPENSTEP 4.2 on SPARC there is no such app yet: the
mouse moves and clicks, and the wheel can be read, but nothing scrolls. Do not install
WheelMouse's own SunWheelMouse driver as well: both want `/dev/wheel`.

## Limits

* Verified only in lemu, on an SS-20 with one processor. No such hardware exists.
* Fast devices plugged into the card itself, no hubs. A USB 1 device is named in the log and
  left alone.
* Only disks and mice. No keyboards, and no booting from USB.
* PROM node `usb`, SBus level 4 (`"IRQ Levels" = "0x37"`), character device 31.
