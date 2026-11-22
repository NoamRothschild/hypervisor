# run these when the machine boot to set up eth0 and an IP addr
ip link set eth0 up
udhcpc -q -n
