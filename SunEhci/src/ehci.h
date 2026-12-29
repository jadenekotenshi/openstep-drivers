/* ehci.h - the EHCI controller and the USB requests SunEhci needs */

/* capability registers */
#define CAP_LENGTH	0x00		/* byte */
#define CAP_HCSPARAMS	0x04
#define CAP_HCCPARAMS	0x08

/* operational registers */
#define OP_CMD		0x00
#define  CMD_RUN	0x00000001
#define  CMD_RESET	0x00000002
#define  CMD_PERIODIC	0x00000010
#define  CMD_ASYNC	0x00000020
#define  CMD_DOORBELL	0x00000040
#define  CMD_ITC_1	0x00010000	/* interrupts after 1 microframe */
#define OP_STS		0x04
#define  STS_INT	0x00000001
#define  STS_ERR	0x00000002
#define  STS_PORT	0x00000004
#define  STS_HOST	0x00000010
#define  STS_ADVANCE	0x00000020
#define  STS_HALTED	0x00001000
#define OP_INTR		0x08
#define OP_SEGMENT	0x10
#define OP_FRAMELIST	0x14
#define OP_ASYNCLIST	0x18
#define OP_CONFIG	0x40
#define OP_PORT(p)	(0x44 + 4 * (p))
#define  PORT_CONNECT	0x00000001
#define  PORT_CHANGE	0x00000002
#define  PORT_ENABLE	0x00000004
#define  PORT_CHANGES	0x0000002a	/* bits cleared by writing 1 */
#define  PORT_RESET	0x00000100
#define  PORT_LINE_K	0x00000400	/* a low speed device */
#define  PORT_LINES	0x00000c00
#define  PORT_POWER	0x00001000
#define  PORT_OWNER	0x00002000	/* the companion has it */

#define LINK_END	1
#define LINK_QH		2

/* queue head; the overlay is laid out like a transfer descriptor */
struct qh {
    unsigned link, chars, caps, current;
    unsigned next, alt, token, page[5];
    unsigned high[5];			/* 64 bit controllers write these */
    unsigned pad[15];			/* 128 bytes in all */
};
#define QH_HIGHSPEED	0x00002000
#define QH_TD_TOGGLE	0x00004000	/* the descriptors have the toggle */
#define QH_HEAD		0x00008000
#define QH_NAKS		0x40000000
#define QH_MULT1	0x40000000

struct qtd {
    unsigned next, alt, token, page[5];
    unsigned high[5];
    unsigned pad[3];			/* 64 bytes in all */
};
#define TD_ACTIVE	0x00000080
#define TD_HALTED	0x00000040
#define TD_ERRORS	0x00000038	/* buffer, babble, transaction */
#define TD_OUT		0x00000000
#define TD_IN		0x00000100
#define TD_SETUP	0x00000200
#define TD_3ERRORS	0x00000c00
#define TD_IOC		0x00008000
#define TD_BYTES(t)	((t) >> 16 & 0x7fff)
#define TD_TOGGLE	0x80000000

/* USB */
#define REQ_CLEAR_FEATURE	1
#define REQ_SET_ADDRESS		5
#define REQ_GET_DESCRIPTOR	6
#define REQ_SET_CONFIGURATION	9
#define REQ_HID_SET_IDLE	10
#define REQ_BULK_RESET		0xff
#define DESC_DEVICE		1
#define DESC_CONFIG		2
#define DESC_INTERFACE		4
#define DESC_ENDPOINT		5
