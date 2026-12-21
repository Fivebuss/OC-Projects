# OC-Projects
This branch contains the source code of a few extra projects that use KPS https://github.com/Fivebuss/OC-KPS

As of now it has:
* udfs: an unmanaged drive filesystem, based on ext2 and fat16. It's decently fast I feel though pretty unoptimized
* * Supports standard filesystem things like managed drives but also:
* * hardlinks
* * symlinks
* * Block device usage
* knet: kps network (creative I know), ipv4/tcp/udp stack based on AR2000AR's ``osinetwork`` though expanded by quite alot
* * Nearly RFC-whatever-whatever compliant
* * Fast. Super fast!
* * Tested out by ardous netcat sessions and so far seems to work great
* * A nightmare to configure

Switch to the branch kps-extras for tars of these\
Or use kpkg in KPS to download and install them locally

``See LICENSE and LICENSEINFO.md``