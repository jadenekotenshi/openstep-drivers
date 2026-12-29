/*
 * wheel_dev.c - /dev/wheel, as WheelMouse.app reads it: a read waits for the
 * wheel and returns one int, the steps since the last read (positive: scroll
 * down). One reader at a time. The same as in WheelMouse.
 */
#import <sys/types.h>
#import <sys/param.h>
#import <sys/uio.h>
#import <sys/errno.h>
#import <driverkit/devsw.h>

extern int sleep(void *chan, int pri);
extern int wakeup(void *chan);
extern int uiomove(void *p, int n, enum uio_rw rw, struct uio *uio);
extern int nulldev(), nodev();

#ifndef PZERO
#define PZERO 25
#endif
#define WHEEL_PRI	(PZERO + 5)	/* above PZERO: signals interrupt it */

/* Kernel threads are not preempted, and only threads come here: no locks. */
static int steps, isOpen;

static int wheelOpen(int dev, int flag)
{
    if (isOpen)
	return EBUSY;
    isOpen = 1;
    steps = 0;
    return 0;
}

static int wheelClose(int dev, int flag)
{
    isOpen = 0;
    return 0;
}

static int wheelRead(int dev, struct uio *uio)
{
    int n;

    if (uio->uio_resid < sizeof n)
	return EINVAL;
    while (steps == 0)
	sleep(&steps, WHEEL_PRI);
    n = steps;
    steps = 0;
    return uiomove(&n, sizeof n, UIO_READ, uio);
}

int wheelInstall(int major)
{
    return IOAddToCdevswAt(major, wheelOpen, wheelClose, wheelRead, nodev,
	nodev, nulldev, nulldev, nodev, nodev, nodev, nodev) >= 0;
}

void wheelMoved(int n)
{
    if (!isOpen || n == 0)
	return;
    steps += n;
    wakeup(&steps);
}
