#!/bin/sh
# install.sh [SunEhci.config] : as root. Copies the driver to /usr/Devices,
# makes /dev/wheel and has the system load the driver at the next start.
# "install.sh remove" undoes that.
PATH=/usr/ucb:/bin:/usr/bin:/usr/etc:/etc; export PATH
N=SunEhci B=${1-SunEhci.config} S=/usr/Devices/System.config/Instance0.table
[ `arch` = sparc ] || { echo "This driver is for SPARC."; exit 1; }
[ -f $S ] || { echo "$S is missing"; exit 1; }
if [ "$B" = remove ]; then
	sed "/^\"Active Drivers\"/s/ $N//" $S > /tmp/ehci.$$
else
	[ -f $B/${N}_reloc ] || { echo "No $N in $B"; exit 1; }
	rm -rf /usr/Devices/$N.config
	cp -r $B /usr/Devices/$N.config || exit 1
	cp $B/Default.table /usr/Devices/$N.config/Instance0.table
	chown -R root.wheel /usr/Devices/$N.config
	[ -c /dev/wheel ] || { mknod /dev/wheel c 31 0; chmod 444 /dev/wheel; }
	if grep "^\"Active Drivers\".*$N" $S > /dev/null
	then cat $S > /tmp/ehci.$$
	else sed "/^\"Active Drivers\"/s/\";/ $N\";/" $S > /tmp/ehci.$$
	fi
	grep "^\"Active Drivers\".*$N" /tmp/ehci.$$ > /dev/null || {
		echo "$S has no list of active drivers."
		rm -f /tmp/ehci.$$; exit 1; }
fi
[ -s /tmp/ehci.$$ ] || exit 1
[ -f $S.before-ehci ] || cp -p $S $S.before-ehci
cat /tmp/ehci.$$ > $S
rm -f /tmp/ehci.$$
grep '^"Active Drivers"' $S
[ "$B" = remove ] && rm -rf /usr/Devices/$N.config
echo "Restart the computer to use the change."
