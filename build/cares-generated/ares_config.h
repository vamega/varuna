/* c-ares configuration for Linux, generated for the varuna Zig build.
 *
 * This replaces the CMake-generated ares_config.h.  It is only used when
 * building the vendored c-ares with `zig build -Ddns=c_ares` (the default
 * bundled path).  Values match what CMake would produce on a modern
 * x86-64 / aarch64 glibc Linux system.
 *
 * Unlike CMake, these values are NOT detected at build time — they are
 * hardcoded for glibc >= 2.36 on Linux.  This is the same minimum implied
 * by varuna's io_uring requirement (io_uring_setup appeared in kernel 5.1,
 * but the feature set we use — IORING_OP_PROVIDE_BUFFERS, multishot accept,
 * etc. — needs kernel >= 5.19, which ships with distros carrying glibc 2.36+).
 *
 * To re-validate against CMake on a given system:
 *   mkdir /tmp/cares-validate && cd /tmp/cares-validate
 *   cmake <path-to>/vendor/c-ares -DCARES_STATIC=ON -DCARES_SHARED=OFF
 *   diff <(grep '#define' ares_config.h | sed 's/\s\+/ /g' | sort) \
 *        <(grep '#define' <path-to>/build/cares-generated/ares_config.h \
 *          | grep -v ARES_CONFIG_H | sed 's/\s\+/ /g' | sort)
 *
 * SPDX-License-Identifier: MIT
 */
#ifndef ARES_CONFIG_H
#define ARES_CONFIG_H

/* ── Type sizes / existence ─────────────────────────────────────────── */
#define HAVE_LONGLONG               1
#define HAVE_STRUCT_ADDRINFO        1
#define HAVE_STRUCT_IN6_ADDR        1
#define HAVE_STRUCT_SOCKADDR_IN6    1
#define HAVE_STRUCT_SOCKADDR_STORAGE 1
#define HAVE_STRUCT_TIMEVAL         1
#define HAVE_STRUCT_SOCKADDR_IN6_SIN6_SCOPE_ID 1

/* ── Headers ────────────────────────────────────────────────────────── */
#define HAVE_ARPA_INET_H            1
#define HAVE_ARPA_NAMESER_H         1
#define HAVE_ARPA_NAMESER_COMPAT_H  1
#define HAVE_ASSERT_H               1
#define HAVE_DLFCN_H                1
#define HAVE_ERRNO_H                1
#define HAVE_FCNTL_H                1
#define HAVE_IFADDRS_H              1
#define HAVE_INTTYPES_H             1
#define HAVE_LIMITS_H               1
#define HAVE_MALLOC_H               1
#define HAVE_MEMORY_H               1
#define HAVE_NETDB_H                1
#define HAVE_NETINET_IN_H           1
#define HAVE_NETINET_TCP_H          1
#define HAVE_NET_IF_H               1
#define HAVE_POLL_H                 1
#define HAVE_SIGNAL_H               1
#define HAVE_STDBOOL_H              1
#define HAVE_STDINT_H               1
#define HAVE_STDLIB_H               1
#define HAVE_STRING_H               1
#define HAVE_STRINGS_H              1
#define HAVE_SYS_EPOLL_H            1
#define HAVE_SYS_IOCTL_H            1
#define HAVE_SYS_PARAM_H            1
#define HAVE_SYS_RANDOM_H           1
#define HAVE_SYS_SELECT_H           1
#define HAVE_SYS_SOCKET_H           1
#define HAVE_SYS_STAT_H             1
#define HAVE_SYS_TIME_H             1
#define HAVE_SYS_TYPES_H            1
#define HAVE_SYS_UIO_H              1
#define HAVE_TIME_H                 1
#define HAVE_UNISTD_H               1
#define HAVE_PTHREAD_H              1

/* ── Symbols / functions ────────────────────────────────────────────── */
#define HAVE_AF_INET6               1
#define HAVE_PF_INET6               1
#define HAVE_CLOCK_GETTIME_MONOTONIC 1
#define HAVE_CONNECT                1
#define HAVE_EPOLL                  1
#define HAVE_FCNTL                  1
#define HAVE_FCNTL_O_NONBLOCK       1
#define HAVE_FREEADDRINFO           1
#define HAVE_GETADDRINFO            1
#define HAVE_GETENV                 1
#define HAVE_GETHOSTNAME            1
#define HAVE_GETNAMEINFO            1
#define HAVE_GETRANDOM              1
#define HAVE_GETIFADDRS             1
#define HAVE_GETSERVBYPORT_R        1
#define HAVE_GETSERVBYNAME_R        1
#define HAVE_GETTIMEOFDAY           1
#define HAVE_IF_INDEXTONAME         1
#define HAVE_IF_NAMETOINDEX         1
#define HAVE_INET_NTOP              1
#define HAVE_INET_PTON              1
#define HAVE_IOCTL                  1
#define HAVE_IOCTL_FIONBIO          1
#define HAVE_IOCTL_SIOCGIFADDR      1
#define HAVE_MEMMEM                 1
#define HAVE_MSG_NOSIGNAL           1
#define HAVE_PIPE                   1
#define HAVE_PIPE2                  1
#define HAVE_POLL                   1
#define HAVE_RECV                   1
#define HAVE_RECVFROM               1
#define HAVE_SEND                   1
#define HAVE_SENDTO                 1
#define HAVE_SETSOCKOPT             1
#define HAVE_SOCKET                 1
#define HAVE_STAT                   1
#define HAVE_STRCASECMP             1
#define HAVE_STRDUP                 1
#define HAVE_STRNCASECMP            1
#define HAVE_STRNLEN                1
#define HAVE_WRITEV                 1
/* Zig's musl has getrandom but lacks arc4random_buf. The simulator
 * substitutes its own arc4random_buf and does not read real entropy. */
#if defined(arc4random_buf) && defined(VARUNA_CARES_USE_GETRANDOM)
#include <stddef.h>
void arc4random_buf(void *, size_t);
#endif
#if defined(arc4random_buf) || !defined(VARUNA_CARES_USE_GETRANDOM)
#define HAVE_ARC4RANDOM_BUF         1
#endif

/* ── Function signatures (Linux with ssize_t + socklen_t) ───────────── */
#define RECVFROM_TYPE_RETV          ssize_t
#define RECVFROM_TYPE_ARG1          int
#define RECVFROM_TYPE_ARG2          void *
#define RECVFROM_TYPE_ARG3          size_t
#define RECVFROM_TYPE_ARG4          int
#define RECVFROM_TYPE_ARG5          struct sockaddr *
#define RECVFROM_QUAL_ARG5
#define RECVFROM_TYPE_ARG6          socklen_t *
#define RECVFROM_TYPE_ARG2_IS_VOID  0
#define RECVFROM_TYPE_ARG5_IS_VOID  0
#define RECVFROM_TYPE_ARG6_IS_VOID  0

#define RECV_TYPE_RETV              ssize_t
#define RECV_TYPE_ARG1              int
#define RECV_TYPE_ARG2              void *
#define RECV_TYPE_ARG3              size_t
#define RECV_TYPE_ARG4              int

#define SEND_TYPE_RETV              ssize_t
#define SEND_TYPE_ARG1              int
#define SEND_TYPE_ARG2              const void *
#define SEND_TYPE_ARG3              size_t
#define SEND_TYPE_ARG4              int

#define GETHOSTNAME_TYPE_ARG2       size_t

#define GETNAMEINFO_QUAL_ARG1
#define GETNAMEINFO_TYPE_ARG1       struct sockaddr *
#define GETNAMEINFO_TYPE_ARG2       socklen_t
#define GETNAMEINFO_TYPE_ARG46      socklen_t
#define GETNAMEINFO_TYPE_ARG7       int

#define GETSERVBYPORT_R_ARGS        6
#define GETSERVBYNAME_R_ARGS        6

/* ── Miscellaneous ──────────────────────────────────────────────────── */
#define CARES_RANDOM_FILE           "/dev/urandom"
#define CARES_THREADS               1

#endif /* ARES_CONFIG_H */
