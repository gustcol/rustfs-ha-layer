# systemd

`rustfs.service.d/10-requires-mounts.conf` is a drop-in for upstream's unit
([deploy/build/rustfs.service](https://github.com/rustfs/rustfs/blob/1.0.7/deploy/build/rustfs.service)).
It adds `RequiresMountsFor=/data/rustfs`, so the service waits for the data filesystem and does not
start on an empty mountpoint. Change the path if your data lives elsewhere.

The same trap applies when you prepare the host: if the dataset or volume that provides the data
path is not mounted yet when you run `mkdir -p /data/rustfs/...`, the directories land on the root
filesystem. Check with `findmnt /data/rustfs` (or `zfs list`) first.
