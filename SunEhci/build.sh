#!/bin/sh
# build.sh : on NEXTSTEP 3.3 or OPENSTEP 4.2 for SPARC with the Developer
# software, builds SunEhci.config in the current directory.
PATH=/usr/ucb:/bin:/usr/bin:/usr/etc:/etc; export PATH
S=`echo $0 | sed 's|[^/]*$||'`src
N=SunEhci O=/tmp/SunEhci.$$ H=/NextDeveloper/Headers KSTATIC=
case `cc -v 2>&1` in *cc-7*) KSTATIC="-static -DOPENSTEP" ;; esac	# 4.2's cc
F="-arch sparc -O -Wall -Wno-format -nostdinc -I$S -I$H -I$H/ansi -I$H/bsd
 $KSTATIC -DKERNEL -DMACH_USER_API -DKERNEL_SERVER_INSTANCE=${N}_instance"
mkdir $O || exit 1
trap "rm -rf $O" 0
cat > $O/instance.m <<X
#import <driverkit/IODevice.h>
#import <kernserv/kern_server_types.h>
kern_server_t ${N}_instance;
@interface ${N}KernelServerInstance : Object
+ (kern_server_t *)kernelServerInstance;
@end
@implementation ${N}KernelServerInstance
+ (kern_server_t *)kernelServerInstance { return &${N}_instance; }
@end
@interface ${N}Version : IODevice
+ (int)driverKitVersionFor$N;
@end
@implementation ${N}Version
+ (int)driverKitVersionFor$N { return IO_DRIVERKIT_VERSION; }
@end
X
echo WIRE > $O/Load_Commands.sect
cc $F -c $S/$N.m -o $O/$N.o || exit 1
cc $F -c $S/wheel_dev.c -o $O/wheel_dev.o || exit 1
cc $F -c $O/instance.m -o $O/instance.o || exit 1
rm -rf $N.config
cp -r $S/$N.config $N.config || exit 1
kl_ld -arch sparc -o $N.config/${N}_reloc $O/$N.o $O/wheel_dev.o \
	$O/instance.o -n $N -l $O/Load_Commands.sect -i ${N}_instance || exit 1
ls -l $N.config
