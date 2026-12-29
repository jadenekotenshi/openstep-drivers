#import <driverkit/driverTypes.h>
#import <driverkit/IOSCSIController.h>
#import <driverkit/scsiTypes.h>
#import <driverkit/generalFuncs.h>
#import <driverkit/kernelDriver.h>
#import <driverkit/interruptMsg.h>
#import <driverkit/sparc/directDevice.h>
#import <driverkit/sparc/IOSPARCDeviceDescription.h>
#import <driverkit/IOConfigTable.h>
#import <machkit/NXLock.h>
#import <kernserv/queue.h>
#import "ehci.h"

/* not declared for drivers */
extern void bzero(void *p, int n);
extern void bcopy(const void *from, void *to, int n);
extern int sprintf(char *to, const char *format, ...);

#define MAX_PORTS	6		/* so that a port is a SCSI target */
#define MAX_TRANSFER	0x10000

enum { NOTHING, MOUSE, DISK, UNKNOWN };	/* what is in a port */

struct port {
    int kind;
    int endpointIn, endpointOut;	/* numbers */
    int packetIn, packetOut;		/* packet sizes */
    int interface;
    unsigned tag;			/* of the last disk command */
    int newDisk;			/* tell the system once */
};

struct command {			/* a SCSI request on its way */
    IOSCSIRequest *request;
    void *buffer;
    vm_task_t client;
    id done;				/* NXConditionLock */
    queue_chain_t link;
};

@interface SunEhci : IOSCSIController
{
    int unit, ports;
    volatile unsigned char *caps, *op;
    char *mem;				/* memory the controller shares, */
    unsigned dvma;			/* and where that sees it */
    volatile struct qh *qhs;
    volatile struct qtd *tds;
    struct port port[MAX_PORTS];
    int mice;				/* first queue head, or -1 */
    int emptyDrives;			/* ports that always are a drive */

    id eventLock;			/* the worker waits for the controller */
    volatile int waiting, waited;
    id workLock;			/* and for work */
    queue_head_t commands;
    int portsChanged, scanned;
}
@end

int wheelInstall(int major);
void wheelMoved(int steps);
