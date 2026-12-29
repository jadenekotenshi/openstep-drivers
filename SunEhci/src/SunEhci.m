/*
 * SunEhci.m - USB 2.0 on an SBus card: disks and a wheel mouse
 *
 * There never was such a card. The emulator lemu has one, "sun-ehci-sbus".
 *
 * Only devices of high speed that are plugged into the card itself work: hubs
 * and slower devices would need more, and the emulator's own are fast ones.
 *
 * The driver is a SCSI controller. Port n is target n - 1, and the system's
 * own disk driver does the rest. The mouse goes where that of the machine
 * goes, the kernel's EventSrcPCPointer, and its wheel to /dev/wheel.
 *
 * Three threads: the I/O thread hears of interrupts and serves the mice, the
 * worker looks after the ports and carries out the disk commands, one at a
 * time, and the clock wakes the worker when a device does not answer.
 */
#define MACH_USER_API	1

#import "SunEhci.h"
#import <objc/objc-runtime.h>

/* ---- kernel functions without public headers, as in SunHme ------------- */

extern caddr_t map_regs(caddr_t addr, unsigned int size, int bustype);
extern unsigned long mb_nbmapalloc(void *map, caddr_t va, int len, int flags,
				   int (*waitfunc)(), caddr_t arg);
extern void *dvmamap;
extern void *kernel_map;
extern int kmem_alloc(void *map, vm_offset_t *addr, vm_size_t size);
extern int splhigh(void);
extern int splx(int s);
extern int PCPatoi(const char *s);

/* struct dev_info and struct dev_reg, by offset */
struct devreg {
    int			bustype;
    caddr_t		addr;
    unsigned int	size;
};
#define DI_NREG(d)	(*(int *)((char *)(d) + 0x10))
#define DI_REG(d)	(*(struct devreg **)((char *)(d) + 0x14))

/* What the kernel's pointer classes hand each other. */
typedef struct {
    ns_time_t time;
    unsigned char buttons;		/* 1 left, 2 right */
    signed char dx, dy;			/* dy grows downwards on SPARC */
    unsigned char pad;
} PointerEvent;

@interface Object (PointerClasses)
+ activePointerDevice;
- (void)dispatchPointerEvent:(PointerEvent *)event;
@end

@interface SunEhci (Private)
- (int)waitForControl:(int)last left:(int *)left;
- (void)clearHalt:(int)p inward:(BOOL)inward;
- (void)lookAtPorts;
@end

/* ---- the shared memory ------------------------------------------------- */

#define MEM_SIZE	0x20000
#define FRAMELIST_OFF	0x0000
#define QH_OFF		0x1000
#define TD_OFF		0x2000
#define SETUP_OFF	0x3000
#define CONTROL_OFF	0x3400
#define CONTROL_SIZE	0x400
#define CBW_OFF		0x3800
#define CSW_OFF		0x3840
#define REPORT_OFF(p)	(0x3900 + 0x40 * (p))
#define REPORT_SIZE	8
#define DATA_OFF	0x10000

/* queue heads: the list's head, one for control, two for each port */
#define QH_ASYNC	0
#define QH_CONTROL	1
#define QH_IN(p)	(2 + 2 * (p))
#define QH_OUT(p)	(3 + 2 * (p))

/* descriptors: the one where all ends, some for the worker, one per mouse */
#define TD_STOP		0
#define TD_WORK		1
#define TD_MOUSE(p)	(32 + (p))

#define DEV(ptr)	(dvma + (unsigned)((char *)(ptr) - mem))

/* the controller is little endian */
static unsigned sw(unsigned v)
{
    return v >> 24 | (v >> 8 & 0xff00) | (v << 8 & 0xff0000) | v << 24;
}

#define RD(r)		sw(*(volatile unsigned *)(op + (r)))
#define WR(r, v)	(*(volatile unsigned *)(op + (r)) = sw(v))

enum { OK, STALLED, FAILED };		/* how a transfer ended */

/* ---- interrupts -------------------------------------------------------- */

#define MAX_UNITS	4
#define INTERRUPTS	(STS_INT | STS_ERR | STS_PORT | STS_HOST | STS_ADVANCE)

static volatile unsigned char *unitOp[MAX_UNITS];
static volatile unsigned unitStatus[MAX_UNITS];
static int units, wheelReady;

static void ehciIntr(void *identity, void *state, unsigned int u)
{
    volatile unsigned *sts;
    unsigned st;

    if (u >= MAX_UNITS || unitOp[u] == 0)
	return;
    sts = (volatile unsigned *)(unitOp[u] + OP_STS);
    st = sw(*sts) & INTERRUPTS;
    if (st) {
	*sts = sw(st);
	if (st == STS_ADVANCE)
	    return;			/* only had to be acknowledged */
	unitStatus[u] |= st;
	IOSendInterrupt(identity, state, IO_DEVICE_INTERRUPT_MSG);
    }
}

@implementation SunEhci

/* ---- queues ------------------------------------------------------------ */

- (void)setQH:(int)n address:(int)address endpoint:(int)endpoint
	packet:(int)packet flags:(unsigned)flags caps:(unsigned)c
{
    volatile struct qh *q = &qhs[n];

    bzero((void *)q, sizeof *q);
    q->chars = sw(address | endpoint << 8 | QH_HIGHSPEED | packet << 16 | flags);
    q->caps = sw(QH_MULT1 | c);
    q->next = q->alt = sw(LINK_END);
}

/* into and out of the asynchronous list, which begins with QH_ASYNC */
- (void)linkQH:(int)n
{
    qhs[n].link = qhs[QH_ASYNC].link;
    qhs[QH_ASYNC].link = sw(DEV(&qhs[n]) | LINK_QH);
}

- (void)unlinkQH:(int)n
{
    unsigned me = sw(DEV(&qhs[n]) | LINK_QH), at;
    int i, hops;

    for (i = QH_ASYNC, hops = 0; qhs[i].link != me; hops++) {
	at = (sw(qhs[i].link) & ~31) - DEV(qhs);
	i = at / sizeof(struct qh);
	if (i == QH_ASYNC || hops > QH_OUT(MAX_PORTS))
	    return;			/* not in the list */
    }
    qhs[i].link = qhs[n].link;

    /*
     * The controller may still have it. It takes back the doorbell when it
     * has let go of all that was not in the list when that was rung.
     */
    for (hops = 0; hops < 2; hops++) {
	for (i = 0; i < 100 && (RD(OP_CMD) & CMD_DOORBELL); i++)
	    IOSleep(1);			/* the first time, that of startQH: */
	if (hops == 0)
	    WR(OP_CMD, RD(OP_CMD) | CMD_DOORBELL);
    }
}

/* Give an idle queue the descriptors from td on. What it keeps is the toggle. */
- (void)startQH:(int)n with:(int)td
{
    volatile struct qh *q = &qhs[n];

    q->next = sw(LINK_END);
    q->alt = sw(LINK_END);
    q->token &= sw(TD_TOGGLE);
    q->next = sw(DEV(&tds[td]));

    /*
     * An idle queue is looked at all the time by a real controller, but the
     * less often by the emulator the longer nothing happens. This wakes it.
     */
    if (!(RD(OP_CMD) & CMD_DOORBELL))
	WR(OP_CMD, RD(OP_CMD) | CMD_DOORBELL);
}

- (void)setTD:(int)n token:(unsigned)token address:(unsigned)address
	length:(int)length last:(BOOL)last
{
    volatile struct qtd *t = &tds[n];
    int i;

    t->next = sw(last ? LINK_END : DEV(&tds[n + 1]));
    t->alt = sw(DEV(&tds[TD_STOP]));	/* where a short answer goes on */
    t->page[0] = sw(address);
    for (i = 1; i < 5; i++)
	t->page[i] = sw((address & ~0xfff) + (i << 12));
    t->token = sw(token | length << 16 | TD_3ERRORS | TD_ACTIVE
	| (last ? TD_IOC : 0));
}

/*
 * Wait until the descriptors from..to are done. Returns how it went, and in
 * *left the bytes that were not transferred.
 */
- (int)waitFor:(int)from to:(int)to queue:(int)n seconds:(int)seconds
	left:(int *)left
{
    unsigned t = 0;
    int i, result = -1;

    waited = 0;
    waiting = seconds * 2 + 1;
    for (;;) {
	for (i = from; i <= to; i++) {
	    t = sw(tds[i].token);
	    if (t & (TD_ACTIVE | TD_HALTED) || TD_BYTES(t))
		break;
	}
	if (i > to)
	    result = OK;
	else if (t & TD_HALTED)
	    result = t & TD_ERRORS ? FAILED : STALLED;
	else if (!(t & TD_ACTIVE))
	    result = OK;		/* it had less to say */
	else if (waited)
	    result = FAILED;
	if (result >= 0)
	    break;
	[eventLock lockWhen:1];
	[eventLock unlockWith:0];
    }
    waiting = 0;
    if (waited && result == FAILED) {
	/* take the descriptors away from the controller */
	[self unlinkQH:n];
	qhs[n].next = qhs[n].alt = sw(LINK_END);
	qhs[n].token &= sw(TD_TOGGLE);
	[self linkQH:n];
    }
    for (*left = 0; from <= to; from++)
	*left += TD_BYTES(sw(tds[from].token));
    return result;
}

/* ---- transfers, by the worker only ------------------------------------- */

/* A request to the device that the control queue is set to. */
- (int)control:(int)type request:(int)request value:(int)value index:(int)index
	length:(int)length got:(int *)got
{
    unsigned char *s = (unsigned char *)mem + SETUP_OFF;
    int td = TD_WORK, left, result;
    BOOL inward = (type & 0x80) != 0;

    s[0] = type; s[1] = request;
    s[2] = value; s[3] = value >> 8;
    s[4] = index; s[5] = index >> 8;
    s[6] = length; s[7] = length >> 8;
    [self setTD:td++ token:TD_SETUP address:dvma + SETUP_OFF length:8 last:NO];
    if (length)
	[self setTD:td++ token:TD_TOGGLE | (inward ? TD_IN : TD_OUT)
	    address:dvma + CONTROL_OFF length:length last:NO];
    [self setTD:td token:TD_TOGGLE | (inward && length ? TD_OUT : TD_IN)
	address:0 length:0 last:YES];
    if (length && inward)			/* a short answer ends as well */
	tds[td - 1].alt = sw(DEV(&tds[td]));
    [self startQH:QH_CONTROL with:TD_WORK];

    /* wait for the last one, or an error before it */
    result = [self waitForControl:td left:&left];
    if (got)
	*got = length ? length - TD_BYTES(sw(tds[TD_WORK + 1].token)) : 0;
    return result;
}

- (int)waitForControl:(int)last left:(int *)left
{
    int i, result;

    /* the data may be short, which waitFor: would take for the end */
    for (i = TD_WORK; i <= last; i++) {
	result = [self waitFor:i to:i queue:QH_CONTROL seconds:5 left:left];
	if (result != OK)
	    return result;
    }
    return OK;
}

/* Bulk data of a disk. */
- (int)bulk:(int)p inward:(BOOL)inward offset:(int)offset length:(int)length
	seconds:(int)seconds got:(int *)got
{
    int td = TD_WORK, n, left, todo = length, result;

    while (todo > 0) {
	n = todo > 0x4000 ? 0x4000 : todo;
	todo -= n;
	[self setTD:td++ token:inward ? TD_IN : TD_OUT address:dvma + offset
	    length:n last:todo == 0];
	offset += n;
    }
    [self startQH:inward ? QH_IN(p) : QH_OUT(p) with:TD_WORK];
    result = [self waitFor:TD_WORK to:td - 1 queue:inward ? QH_IN(p) : QH_OUT(p)
	seconds:seconds left:&left];
    if (got)
	*got = length - left;
    return result;
}

- (void)setControl:(int)address packet:(int)packet
{
    [self unlinkQH:QH_CONTROL];
    [self setQH:QH_CONTROL address:address endpoint:0 packet:packet
	flags:QH_TD_TOGGLE | QH_NAKS caps:0];
    [self linkQH:QH_CONTROL];
}

/* ---- disks: SCSI commands in USB's "bulk only" envelope ---------------- */

- (void)clearHalt:(int)p inward:(BOOL)inward
{
    int n = inward ? QH_IN(p) : QH_OUT(p);

    [self setControl:p + 1 packet:64];
    [self control:0x02 request:REQ_CLEAR_FEATURE value:0
	index:inward ? port[p].endpointIn | 0x80 : port[p].endpointOut
	length:0 got:0];
    qhs[n].next = qhs[n].alt = sw(LINK_END);
    qhs[n].token = 0;			/* its toggle begins anew */
}

- (void)resetDisk:(int)p
{
    [self setControl:p + 1 packet:64];
    [self control:0x21 request:REQ_BULK_RESET value:0
	index:port[p].interface length:0 got:0];
    [self clearHalt:p inward:YES];
    [self clearHalt:p inward:NO];
}

/*
 * One command; its data is at DATA_OFF. Returns the SCSI status (0 good, 2
 * look at the sense data) or -1, and in *moved the bytes transferred.
 */
- (int)scsi:(unsigned char *)cdb cdbLength:(int)cdbLength port:(int)p
	read:(BOOL)read length:(int)length seconds:(int)seconds
	moved:(int *)moved
{
    unsigned char *w = (unsigned char *)mem + CBW_OFF;
    unsigned char *s = (unsigned char *)mem + CSW_OFF;
    int result, got, left;

    *moved = 0;
    bzero(w, 31);
    *(unsigned *)w = sw(0x43425355);
    *(unsigned *)(w + 4) = ++port[p].tag;
    *(unsigned *)(w + 8) = sw(length);
    w[12] = read ? 0x80 : 0;
    w[14] = cdbLength;
    bcopy(cdb, w + 15, cdbLength);
    if ([self bulk:p inward:NO offset:CBW_OFF length:31 seconds:5 got:0] != OK)
	goto failed;
    if (length) {
	result = [self bulk:p inward:read offset:DATA_OFF length:length
	    seconds:seconds got:moved];
	if (result == STALLED)
	    [self clearHalt:p inward:read];
	else if (result != OK)
	    goto failed;
    }
    result = [self bulk:p inward:YES offset:CSW_OFF length:13 seconds:seconds
	got:&got];
    if (result == STALLED) {
	[self clearHalt:p inward:YES];
	result = [self bulk:p inward:YES offset:CSW_OFF length:13 seconds:seconds
	    got:&got];
    }
    if (result != OK || got != 13 || *(unsigned *)s != sw(0x53425355)
	|| *(unsigned *)(s + 4) != port[p].tag || s[12] > 1)
	goto failed;
    left = sw(*(unsigned *)(s + 8));
    if (left > 0 && left <= length && length - left < *moved)
	*moved = length - left;
    return s[12] ? 2 : 0;
failed:
    [self resetDisk:p];
    return -1;
}

/*
 * To or from the memory of a request. The disk driver's is the kernel's; that
 * of a program that reads /dev/rsd... is mapped a page at a time.
 */
- (BOOL)copy:(struct command *)c length:(int)length toClient:(BOOL)toClient
{
    char *a = c->buffer, *b = mem + DATA_OFF;
    unsigned physical, mapped;
    int n;

    if (c->client == IOVmTaskSelf()) {
	bcopy(toClient ? b : a, toClient ? a : b, length);
	return YES;
    }
    for (; length > 0; length -= n, a += n, b += n) {
	n = 0x1000 - ((unsigned)a & 0xfff);
	if (n > length)
	    n = length;
	if (IOPhysicalFromVirtual(c->client, (vm_address_t)a, &physical)
	    != IO_R_SUCCESS || IOMapPhysicalIntoIOTask(physical & ~0xfff,
	    0x1000, &mapped) != IO_R_SUCCESS)
	    return NO;
	mapped |= (unsigned)a & 0xfff;
	bcopy(toClient ? b : (char *)mapped, toClient ? (char *)mapped : b, n);
	IOUnmapPhysicalFromIOTask(mapped & ~0xfff, 0x1000);
    }
    return YES;
}

static void sense(IOSCSIRequest *r, int key, int code)
{
    unsigned char *s = (unsigned char *)&r->senseData;

    bzero(s, sizeof r->senseData);
    s[0] = 0x70;
    s[2] = key;
    s[7] = 10;
    s[12] = code;
    r->scsiStatus = 2;
    r->driverStatus = SR_IOST_CHKSV;
}

/* A drive without a disk, for a port that is to be one always. */
- (void)emptyDrive:(struct command *)c
{
    IOSCSIRequest *r = c->request;
    unsigned char *cdb = (unsigned char *)&r->cdb;
    unsigned char *d = (unsigned char *)mem + DATA_OFF;

    if (cdb[0] == 0x12) {		/* inquiry */
	bzero(d, 36);
	d[1] = 0x80;			/* the disk can be taken out */
	d[2] = d[3] = 2;
	d[4] = 31;
	bcopy("USB     Port            1.0 ", d + 8, 28);
	r->bytesTransferred = r->maxTransfer < 36 ? r->maxTransfer : 36;
	[self copy:c length:r->bytesTransferred toClient:YES];
	r->driverStatus = SR_IOST_GOOD;
    } else {
	sense(r, 2, 0x3a);		/* not ready, no medium */
    }
}

- (void)carryOut:(struct command *)c
{
    static char lengths[8] = { 6, 10, 10, 0, 16, 12, 0, 0 };
    IOSCSIRequest *r = c->request;
    unsigned char cdb[16], *d;
    int p = r->target, length = r->maxTransfer, moved, status, n;

    r->bytesTransferred = 0;
    r->scsiStatus = 0;
    if (p >= ports || r->lun || (port[p].kind != DISK && p >= emptyDrives)) {
	r->driverStatus = SR_IOST_SELTO;
	return;
    }
    if (port[p].kind != DISK) {
	[self emptyDrive:c];
	return;
    }
    bzero(cdb, sizeof cdb);
    bcopy(&r->cdb, cdb, sizeof r->cdb < 16 ? sizeof r->cdb : 16);
    n = r->cdbLength ? r->cdbLength : lengths[cdb[0] >> 5];
    if (length < 0 || length > MAX_TRANSFER || n == 0) {
	r->driverStatus = SR_IOST_CMDREJ;
	return;
    }
    if (port[p].newDisk && cdb[0] != 0x12) {
	port[p].newDisk = 0;
	sense(r, 6, 0x28);		/* attention, another disk */
	return;
    }
    if (length && !r->read && ![self copy:c length:length toClient:NO]) {
	r->driverStatus = SR_IOST_MEMALL;
	return;
    }
    status = [self scsi:cdb cdbLength:n port:p read:r->read length:length
	seconds:r->timeoutLength > 0 ? r->timeoutLength : 10 moved:&moved];
    if (status < 0) {
	r->driverStatus = port[p].kind == DISK ? SR_IOST_HW : SR_IOST_SELTO;
	return;
    }
    if (moved && r->read && ![self copy:c length:moved toClient:YES]) {
	r->driverStatus = SR_IOST_MEMALL;
	return;
    }
    r->bytesTransferred = moved;
    r->scsiStatus = status;
    r->driverStatus = SR_IOST_GOOD;
    if (status == 0)
	return;
    r->driverStatus = SR_IOST_CHKSNV;
#ifdef OPENSTEP
    if (r->ignoreChkcond)
	return;
#endif
    bzero(cdb, sizeof cdb);
    cdb[0] = 0x03;			/* request sense */
    cdb[4] = n = sizeof r->senseData > 18 ? 18 : sizeof r->senseData;
    d = (unsigned char *)mem + DATA_OFF;
    bzero(d, n);
    if ([self scsi:cdb cdbLength:6 port:p read:YES length:n seconds:5
	moved:&moved] == 0) {
	bcopy(d, &r->senseData, n);
	r->driverStatus = SR_IOST_CHKSV;
    }
}

/* ---- mice -------------------------------------------------------------- */

- (void)askMouse:(int)p
{
    [self setTD:TD_MOUSE(p) token:TD_IN address:dvma + REPORT_OFF(p)
	length:REPORT_SIZE last:YES];
    [self startQH:QH_IN(p) with:TD_MOUSE(p)];
}

- (void)pointMice
{
    volatile unsigned *f = (volatile unsigned *)(mem + FRAMELIST_OFF);
    unsigned to = sw(mice < 0 ? LINK_END : DEV(&qhs[mice]) | LINK_QH);
    int i;

    for (i = 0; i < 1024; i++)
	f[i] = i % 8 ? sw(LINK_END) : to;	/* 125 times a second */
    if (mice >= 0)
	WR(OP_CMD, RD(OP_CMD) | CMD_PERIODIC);
    else
	WR(OP_CMD, RD(OP_CMD) & ~CMD_PERIODIC);
}

- (void)addMouse:(int)p
{
    [self setQH:QH_IN(p) address:p + 1 endpoint:port[p].endpointIn
	packet:port[p].packetIn flags:0 caps:1];
    qhs[QH_IN(p)].link = sw(mice < 0 ? LINK_END : DEV(&qhs[mice]) | LINK_QH);
    [self askMouse:p];
    mice = QH_IN(p);
    [self pointMice];
}

- (void)removeMouse:(int)p
{
    unsigned me = sw(DEV(&qhs[QH_IN(p)]) | LINK_QH), next = qhs[QH_IN(p)].link;
    int i;

    if (mice == QH_IN(p))
	mice = sw(next) & LINK_END ? -1 :
	    (int)(((sw(next) & ~31) - DEV(qhs)) / sizeof(struct qh));
    for (i = 0; i < ports; i++)
	if (port[i].kind == MOUSE && qhs[QH_IN(i)].link == me)
	    qhs[QH_IN(i)].link = next;
    [self pointMice];
    IOSleep(20);			/* the controller has left it by then */
}

/* The buttons, x, y (down positive), and the wheel (up positive). */
- (void)mouseSays:(signed char *)report length:(int)length
{
    PointerEvent event;
    Class class = objc_getClass("PCPointer");
    id source = nil;

    if (length < 3)
	return;
    if (length > 3 && wheelReady)
	wheelMoved(-report[3]);
    if (class != nil && [class activePointerDevice] != nil)
	object_getInstanceVariable([class activePointerDevice], "target",
	    (void **)&source);
    if (source == nil)
	return;				/* nobody is looking yet */
    IOGetTimestamp(&event.time);
    event.buttons = report[0] & 3;
    event.dx = report[1];
    event.dy = report[2];
    event.pad = 0;
    [source dispatchPointerEvent:&event];
}

- (void)serveMice
{
    signed char report[REPORT_SIZE];
    unsigned t;
    int p, n;

    for (p = 0; p < ports; p++) {
	if (port[p].kind != MOUSE)
	    continue;
	t = sw(tds[TD_MOUSE(p)].token);
	if (t & (TD_ACTIVE | TD_HALTED))
	    continue;
	n = REPORT_SIZE - TD_BYTES(t);
	bcopy(mem + REPORT_OFF(p), report, REPORT_SIZE);
	[self askMouse:p];
	[self mouseSays:report length:n];
    }
}

/* ---- ports ------------------------------------------------------------- */

- (void)setPort:(int)p clear:(unsigned)clear set:(unsigned)set
{
    WR(OP_PORT(p), (RD(OP_PORT(p)) & ~(PORT_CHANGES | clear)) | set);
}

- (void)forget:(int)p
{
    int kind = port[p].kind;

    port[p].kind = NOTHING;
    if (kind == DISK) {
	[self unlinkQH:QH_IN(p)];
	[self unlinkQH:QH_OUT(p)];
    } else if (kind == MOUSE) {
	[self removeMouse:p];
    }
    if (kind != NOTHING)
	IOLog("%s: port %d is empty\n", [self name], p + 1);
}

/* Find out what a device is, and get it going. It is reset and enabled. */
- (BOOL)meet:(int)p
{
    unsigned char *d = (unsigned char *)mem + CONTROL_OFF, *e;
    struct port new;
    int i, got, config, kind = NOTHING, vendor, product, class;

    bzero(&new, sizeof new);
    [self setControl:0 packet:64];
    if ([self control:0 request:REQ_SET_ADDRESS value:p + 1 index:0 length:0
	got:0] != OK)
	return NO;
    IOSleep(10);
    [self setControl:p + 1 packet:64];
    if ([self control:0x80 request:REQ_GET_DESCRIPTOR value:DESC_DEVICE << 8
	index:0 length:18 got:&got] != OK || got < 18)
	return NO;
    vendor = d[8] | d[9] << 8;
    product = d[10] | d[11] << 8;
    class = d[4];
    if ([self control:0x80 request:REQ_GET_DESCRIPTOR value:DESC_CONFIG << 8
	index:0 length:CONTROL_SIZE got:&got] != OK || got < 9)
	return NO;
    config = d[5];
    for (i = 0; i + 2 <= got && d[i] >= 2 && i + d[i] <= got; i += d[i]) {
	e = d + i;
	if (e[1] == DESC_INTERFACE && e[0] >= 9) {
	    if (kind != NOTHING && new.endpointIn)
		break;			/* the first that will do */
	    kind = NOTHING;
	    if (e[3])
		continue;
	    class = e[5];
	    if (e[5] == 8 && e[6] == 6 && e[7] == 0x50)
		kind = DISK;
	    else if (e[5] == 3 && e[6] == 1 && e[7] == 2)
		kind = MOUSE;
	    new.interface = e[2];
	    new.endpointIn = new.endpointOut = 0;
	} else if (e[1] == DESC_ENDPOINT && e[0] >= 7 && kind != NOTHING) {
	    if ((e[3] & 3) != (kind == DISK ? 2 : 3))
		continue;
	    if (e[2] & 0x80) {
		new.endpointIn = e[2] & 15;
		new.packetIn = (e[4] | e[5] << 8) & 0x7ff;
	    } else {
		new.endpointOut = e[2] & 15;
		new.packetOut = (e[4] | e[5] << 8) & 0x7ff;
	    }
	}
    }
    if (!new.endpointIn || (kind == DISK && !new.endpointOut)) {
	IOLog("%s: port %d: device %04x:%04x of class %d, no driver\n",
	    [self name], p + 1, vendor, product, class);
	port[p].kind = UNKNOWN;
	return YES;
    }
    if ([self control:0 request:REQ_SET_CONFIGURATION value:config index:0
	length:0 got:0] != OK)
	return NO;
    IOLog("%s: port %d: %s %04x:%04x\n", [self name], p + 1,
	kind == DISK ? "disk" : "mouse", vendor, product);
    port[p] = new;
    if (kind == DISK) {
	[self setQH:QH_IN(p) address:p + 1 endpoint:new.endpointIn
	    packet:new.packetIn flags:QH_NAKS caps:0];
	[self setQH:QH_OUT(p) address:p + 1 endpoint:new.endpointOut
	    packet:new.packetOut flags:QH_NAKS caps:0];
	[self linkQH:QH_IN(p)];
	[self linkQH:QH_OUT(p)];
	port[p].newDisk = scanned;
	port[p].kind = kind;
    } else {
	/* only speak when something has changed; it may refuse */
	[self control:0x21 request:REQ_HID_SET_IDLE value:0
	    index:new.interface length:0 got:0];
	port[p].kind = kind;
	[self addMouse:p];
    }
    return YES;
}

- (void)lookAtPort:(int)p
{
    unsigned v = RD(OP_PORT(p));
    int i, try;

    if (v & PORT_CHANGES)
	WR(OP_PORT(p), v);		/* seen */
    if ((v & PORT_CHANGE) || !(v & PORT_CONNECT))
	[self forget:p];
    if (!(v & PORT_CONNECT) || (v & PORT_OWNER) || port[p].kind != NOTHING)
	return;
    IOSleep(100);			/* the plug is in by then */
    for (try = 0; try < 3; try++) {
	v = RD(OP_PORT(p));
	if (!(v & PORT_CONNECT))
	    return;
	if ((v & PORT_LINES) != PORT_LINE_K) {
	    [self setPort:p clear:PORT_ENABLE set:PORT_RESET];
	    IOSleep(50);
	    [self setPort:p clear:PORT_RESET set:0];
	    for (i = 0; i < 10 && (RD(OP_PORT(p)) & PORT_RESET); i++)
		IOSleep(1);
	    IOSleep(10);
	    v = RD(OP_PORT(p));
	}
	if (!(v & PORT_ENABLE)) {
	    /* it is slow: the other controller's, which has no driver */
	    IOLog("%s: port %d: a device of USB 1, which is not supported\n",
		[self name], p + 1);
	    [self setPort:p clear:0 set:PORT_OWNER];
	    return;
	}
	if ([self meet:p])
	    return;
    }
    IOLog("%s: port %d: the device does not answer\n", [self name], p + 1);
    port[p].kind = UNKNOWN;
}

/* ---- threads ----------------------------------------------------------- */

- (void)work
{
    struct command *c;
    int p, look;

    for (;;) {
	[workLock lockWhen:1];
	look = portsChanged;
	portsChanged = 0;
	c = 0;
	if (!look && !queue_empty(&commands)) {
	    c = (struct command *)queue_first(&commands);
	    queue_remove(&commands, c, struct command *, link);
	}
	[workLock unlockWith:portsChanged || !queue_empty(&commands)];
	if (look) {
	    for (p = 0; p < ports; p++)
		[self lookAtPort:p];
	    scanned = 1;
	}
	if (c) {
	    [self carryOut:c];
	    [c->done lock];
	    [c->done unlockWith:1];
	}
    }
}

static void worker(SunEhci *me)
{
    [me work];
}

- (void)signal
{
    [eventLock lock];
    [eventLock unlockWith:1];
}

- (void)watch
{
    for (;;) {
	IOSleep(500);
	if (waiting > 0 && --waiting == 0) {
	    waited = 1;
	    [self signal];
	}
    }
}

static void clock(SunEhci *me)
{
    [me watch];
}

- (void)lookAtPorts
{
    [workLock lock];
    portsChanged = 1;
    [workLock unlockWith:1];
}

- (void)interruptOccurred
{
    unsigned st;
    int s = splhigh();

    st = unitStatus[unit];
    unitStatus[unit] = 0;
    splx(s);
    if (st & STS_HOST)
	IOLog("%s: the controller has stopped\n", [self name]);
    if (st & STS_PORT)
	[self lookAtPorts];
    if (st & (STS_INT | STS_ERR)) {
	[self serveMice];
	[self signal];
    }
}

/* ---- the controller ---------------------------------------------------- */

- (BOOL)getHandler:(IOInterruptHandler *)handler level:(unsigned int *)ipl
	argument:(unsigned int *)arg forInterrupt:(unsigned int)localInterrupt
{
    *handler = ehciIntr;
    *ipl = 3;
    *arg = unit;
    return YES;
}

- (BOOL)start
{
    int i;

    WR(OP_INTR, 0);
    WR(OP_CMD, RD(OP_CMD) & ~CMD_RUN);
    for (i = 0; i < 20 && !(RD(OP_STS) & STS_HALTED); i++)
	IOSleep(1);
    WR(OP_CMD, CMD_RESET);
    for (i = 0; i < 250 && (RD(OP_CMD) & CMD_RESET); i++)
	IOSleep(1);
    if (RD(OP_CMD) & CMD_RESET) {
	IOLog("%s: the controller does not reset\n", [self name]);
	return NO;
    }
    [self setQH:QH_ASYNC address:0 endpoint:0 packet:64 flags:QH_HEAD caps:0];
    qhs[QH_ASYNC].token = sw(TD_HALTED);
    qhs[QH_ASYNC].link = sw(DEV(&qhs[QH_ASYNC]) | LINK_QH);
    tds[TD_STOP].next = tds[TD_STOP].alt = sw(LINK_END);
    tds[TD_STOP].token = 0;
    mice = -1;
    if (sw(*(volatile unsigned *)(caps + CAP_HCCPARAMS)) & 1)
	WR(OP_SEGMENT, 0);
    WR(OP_FRAMELIST, dvma + FRAMELIST_OFF);
    WR(OP_ASYNCLIST, DEV(&qhs[QH_ASYNC]));
    [self pointMice];
    WR(OP_CMD, CMD_RUN | CMD_ASYNC | CMD_ITC_1);
    WR(OP_CONFIG, 1);			/* the ports are ours */
    IOSleep(5);
    for (i = 0; i < ports; i++)
	[self setPort:i clear:0 set:PORT_POWER];
    IOSleep(20);
    WR(OP_STS, STS_INT | STS_ERR | STS_PORT);
    WR(OP_INTR, INTERRUPTS);
    return YES;
}

+ (BOOL)probe:deviceDescription
{
    SunEhci *me = [self alloc];

    return me != nil && [me initFromDeviceDescription:deviceDescription] != nil;
}

- initFromDeviceDescription:deviceDescription
{
    char *info = (char *)[deviceDescription getDeviceInfo], name[20];
    volatile unsigned *config;
    struct devreg *reg;
    const char *s;
    int i;

    if (units >= MAX_UNITS || info == 0 || DI_NREG(info) < 2)
	return [super free];
    reg = DI_REG(info);
    config = (volatile unsigned *)map_regs(reg[0].addr, reg[0].size,
	reg[0].bustype);
    /* the card's other half is called "usb" as well */
    if (config == 0 || sw(config[2]) >> 8 != 0x0c0320)
	return [super free];
    if ([super initFromDeviceDescription:deviceDescription] == nil)
	return [super free];
    unit = units;
    sprintf(name, "ehci%d", unit);
    [self setName:name];
    [self setDeviceKind:"USB"];
    [self setUnit:unit];
    caps = (volatile unsigned char *)map_regs(reg[1].addr, reg[1].size,
	reg[1].bustype);
    if (caps == 0 || kmem_alloc(kernel_map, (vm_offset_t *)&mem, MEM_SIZE)) {
	IOLog("%s: no memory\n", name);
	return [super free];
    }
    bzero(mem, MEM_SIZE);
    dvma = mb_nbmapalloc(dvmamap, mem, MEM_SIZE, 0x40, 0, 0);
    if (dvma == 0 || (dvma & 0xfff)) {
	IOLog("%s: no DMA memory\n", name);
	return [super free];
    }
    op = caps + caps[CAP_LENGTH];
    qhs = (volatile struct qh *)(mem + QH_OFF);
    tds = (volatile struct qtd *)(mem + TD_OFF);
    ports = sw(*(volatile unsigned *)(caps + CAP_HCSPARAMS)) & 15;
    if (ports > MAX_PORTS)
	ports = MAX_PORTS;
    s = [[deviceDescription configTable] valueForStringKey:"Empty Drives"];
    emptyDrives = s ? PCPatoi(s) : 0;

    eventLock = [[NXConditionLock alloc] initWith:0];
    workLock = [[NXConditionLock alloc] initWith:0];
    queue_init(&commands);
    unitOp[unit] = op;
    units++;
    if (![self start] || [self enableAllInterrupts] != IO_R_SUCCESS
	|| [self startIOThread] != IO_R_SUCCESS) {
	unitOp[unit] = 0;
	IOLog("%s: cannot start\n", name);
	return nil;
    }
    IOLog("%s: USB 2.0, %d ports\n", name, ports);
    if (!wheelReady) {
	s = [[deviceDescription configTable] valueForStringKey:
	    "Character Major"];
	wheelReady = wheelInstall(s ? PCPatoi(s) : 31);
	if (!wheelReady)
	    IOLog("%s: /dev/wheel belongs to another driver\n", name);
    }
    IOForkThread((IOThreadFunc)worker, self);
    IOForkThread((IOThreadFunc)clock, self);
    [self lookAtPorts];
    for (i = 0; i < 100 && !scanned; i++)
	IOSleep(100);			/* the disks have to be known now */
    [self reserveTarget:7 lun:0 forOwner:self];
    [self registerDevice];
    return self;
}

/* ---- for the disk driver ----------------------------------------------- */

- (sc_status_t)executeRequest:(IOSCSIRequest *)request buffer:(void *)buffer
	client:(vm_task_t)client
{
    struct command c;

    c.request = request;
    c.buffer = buffer;
    c.client = client;
    c.done = [[NXConditionLock alloc] initWith:0];
    [workLock lock];
    queue_enter(&commands, &c, struct command *, link);
    [workLock unlockWith:1];
    [c.done lockWhen:1];
    [c.done unlock];
    [c.done free];
    return request->driverStatus;
}

- (sc_status_t)resetSCSIBus
{
    return SR_IOST_GOOD;		/* commands do not get stuck */
}

- (unsigned)maxTransfer
{
    return MAX_TRANSFER;
}

- (int)numberOfTargets
{
    return 8;
}

- (void)getDMAAlignment:(IODMAAlignment *)alignment
{
    alignment->readStart = alignment->writeStart = 1;
    alignment->readLength = alignment->writeLength = 1;
}

@end
