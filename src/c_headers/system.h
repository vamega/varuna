// Structs of the operating system that the Zig standard library lacks.
#ifdef __APPLE__
#include <fcntl.h>
#include <sys/statvfs.h>
#else
#include <asm/statfs.h>
#include <linux/openat2.h>
#endif
