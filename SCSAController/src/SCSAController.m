/*
 * SCSAController.m: lets DriverKit's SCSI disks and tapes use the SunOS-style
 * SCSI driver (esp) in the SPARC kernel. Replaces NeXT's driver of the same
 * name, written from what that one does.
 *
 * NeXT's driver told the waiting thread that its command was done through an
 * NXConditionLock. That lock is for threads, but the news comes from the SCSI
 * interrupt: if the interrupt finds the thread inside the lock, it spins for
 * ever. A disk that answers in well under a millisecond does that. Here the
 * interrupt only sets a flag and wakes the thread.
 */
#import <driverkit/IOSCSIController.h>
#import <driverkit/generalFuncs.h>
#import <driverkit/kernelDriver.h>
#import <driverkit/scsiTypes.h>
#import <machkit/NXLock.h>

@interface SCSAController : IOSCSIController
{
}
@end

/* The kernel's SCSI interface, as far as it is used here */
struct scsa_addr {
	void		*a_tran;
	u_short		a_target;
	u_char		a_lun;
	u_char		a_sublun;
};

struct scsa_pkt {
	void		*p_next;
	struct scsa_addr p_addr;
	void		*p_private;	/* 0x0c */
	int		(*p_comp)();	/* 0x10: called from the interrupt */
	u_int		p_flags;	/* 0x14 */
	int		p_time;		/* 0x18: seconds */
	u_char		*p_scbp;	/* 0x1c: status */
	u_char		*p_cdbp;	/* 0x20 */
	int		p_resid;	/* 0x24 */
	u_char		p_reason;	/* 0x28 */
	u_char		p_state;	/* 0x29 */
	u_char		p_statistics;	/* 0x2a */
	u_char		p_2b;		/* 0x2b */
};

struct scsa_buf {			/* struct buf of the kernel */
	int		b_flags;	/* 0x00: 1 is B_READ */
	void		*b_cdb;		/* 0x04 */
	int		b_08[2];
	struct scsa_pkt	*b_pkt;		/* 0x10 */
	int		b_bcount;	/* 0x14 */
	int		b_18[2];
	void		*b_addr;	/* 0x20 */
	int		b_24[8];	/* to 0x44 */
};

#define SLEEP_FUNC	((int (*)())1)

/* p_reason */
#define CMD_CMPLT	0
#define CMD_INCOMPLETE	1
#define CMD_RESET	4
#define CMD_TIMEOUT	6
/* p_state */
#define STATE_GOT_BUS	0x01
#define STATE_GOT_STATUS 0x10

extern void		*scsa_Transport;
extern struct scsa_pkt	*scsi_resalloc(struct scsa_addr *, int, int,
				struct scsa_buf *, int (*)());
extern void		scsi_resfree(struct scsa_pkt *);
extern int		pkt_transport(struct scsa_pkt *);
extern void		assert_wait(void *event, int interruptible);
#undef thread_wakeup
extern void		thread_wakeup(void *event);
#undef thread_block
extern void		thread_block(void);
extern void		bcopy(), bzero();

static id		cmdLock;	/* NXLock: one command at a time */
static volatile int	cmdDone;	/* set by the interrupt */

/* At interrupt level, or under pkt_transport() if the disk was that quick */
static int
scsaCallback(struct scsa_pkt *pkt)
{
	cmdDone = 1;
	thread_wakeup((void *)&cmdDone);
	return 1;
}

static void
scsaWait(void)
{
	while (!cmdDone) {
		assert_wait((void *)&cmdDone, 0);
		/*
		 * Done since the test above: that wakeup came before the
		 * assert_wait(), so wake ourselves.
		 */
		if (cmdDone)
			thread_wakeup((void *)&cmdDone);
		thread_block();
	}
}

static int
cdbLength(IOSCSIRequest *req)
{
	switch (*(u_char *)&req->cdb >> 5) {
	case 0:		return 6;
	case 1:
	case 2:		return 10;
	case 5:		return 12;
	case 6:		return req->cdbLength ? req->cdbLength : 6;
	case 7:		return req->cdbLength ? req->cdbLength : 10;
	}
	return 0;
}

@implementation SCSAController

+ (BOOL)probe:deviceDescription
{
	return [[self alloc] initFromDeviceDescription:deviceDescription] != nil;
}

- initFromDeviceDescription:deviceDescription
{
	int lun;

	if ([super initFromDeviceDescription:deviceDescription] == nil) {
		IOLog("SCSAController: initFromDeviceDescription failed\n");
		return [super free];
	}
	cmdLock = [[NXLock alloc] init];
	[self resetStats];
	for (lun = 0; lun < 8; lun++)
		[self reserveTarget:7 lun:lun forOwner:self];
	[self resetSCSIBus];
	[self registerDevice];
	return self;
}

/* The kernel has reset the bus by now; this gives the disks time after it. */
- (sc_status_t)resetSCSIBus
{
	IOLog("Resetting SCSI Bus...\n");
	IOSleep(6000);
	return SR_IOST_GOOD;
}

- (unsigned)maxTransfer
{
	return 0x10000;
}

- (sc_status_t)executeRequest:(IOSCSIRequest *)req
	buffer:(void *)buffer
	client:(vm_task_t)client
{
	struct scsa_addr addr;
	struct scsa_buf buf;
	struct scsa_pkt *pkt;
	int len = cdbLength(req), status, rtn;

	if (len == 0) {
		IOLog("SCSAController: unknown command group, opcode %x\n",
			*(u_char *)&req->cdb);
		return req->driverStatus = SR_IOST_CMDREJ;
	}

	[cmdLock lock];
	addr.a_tran = scsa_Transport;
	addr.a_target = req->target;
	addr.a_lun = req->lun;
	addr.a_sublun = 0;
	bzero(&buf, sizeof buf);
	buf.b_flags = req->read ? 1 : 0;
	buf.b_cdb = &req->cdb;
	buf.b_bcount = req->maxTransfer;
	buf.b_addr = buffer;
	pkt = scsi_resalloc(&addr, len, 1, req->maxTransfer > 0 ? &buf : 0,
		SLEEP_FUNC);
	if (pkt == 0) {
		[cmdLock unlock];
		IOLog("SCSAController: no packet\n");
		return req->driverStatus = SR_IOST_MEMALL;
	}
	bcopy(&req->cdb, pkt->p_cdbp, len);
	pkt->p_2b = 0xff;
	pkt->p_flags = 0;
	pkt->p_comp = scsaCallback;
	pkt->p_time = req->timeoutLength;
	pkt->p_private = &buf;
	buf.b_pkt = pkt;

	cmdDone = 0;
	if ((rtn = pkt_transport(pkt)) != 1) {
		IOLog("SCSAController: pkt_transport returns %d\n", rtn);
		req->driverStatus = SR_IOST_SELTO;
		goto out;
	}
	scsaWait();

	status = *pkt->p_scbp & 0x3e;
	switch (pkt->p_reason) {
	case CMD_CMPLT:
		switch (status) {
		case 0:
			req->driverStatus = SR_IOST_GOOD;
			req->scsiStatus = status;
			break;
		case 2:			/* check condition */
			req->driverStatus = SR_IOST_CHKSNV;
			req->scsiStatus = status;
			break;
		case 8:			/* busy */
			req->driverStatus = SR_IOST_BADST;
			req->scsiStatus = status;
			break;
		default:
			IOLog("SCSAController: bad status %x\n", status);
			req->driverStatus = SR_IOST_INVALID;
		}
		break;
	case CMD_INCOMPLETE:
		if (pkt->p_state == STATE_GOT_BUS)
			req->driverStatus = SR_IOST_SELTO;
		else {
			if (pkt->p_state & STATE_GOT_STATUS)
				req->scsiStatus = status;
			req->driverStatus = SR_IOST_BADST;
		}
		break;
	case CMD_RESET:
		req->driverStatus = SR_IOST_RESET;
		break;
	case CMD_TIMEOUT:
		req->driverStatus = SR_IOST_IOTO;
		break;
	default:
		IOLog("SCSAController: bad reason %x\n", pkt->p_reason);
		req->driverStatus = SR_IOST_INVALID;
	}
	req->bytesTransferred = req->maxTransfer - pkt->p_resid;
out:
	scsi_resfree(pkt);
	[cmdLock unlock];
	return req->driverStatus;
}

@end
