// M4-NETIF-007 evidence helper (not product code). Emulates the client unit's
// `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6` without systemd: it installs a seccomp
// filter (after PR_SET_NO_NEW_PRIVS, so it needs no privilege and only removes abilities) that
// makes socket() and socketpair() fail with EAFNOSUPPORT for every other family, as systemd's
// filter does. It then shows that getifaddrs fails (it needs AF_NETLINK) while if_nametoindex,
// SIOCGIFFLAGS and SO_BINDTOIFINDEX work, and finally execs the given command under the same
// filter. Build (swift:6.2.3-jammy): clang -O2 -Wall -o restrict-address-families
// restrict-address-families.c
// Prints no interface name, index or address: only call results.
#include <errno.h>
#include <ifaddrs.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <net/if.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef SO_BINDTOIFINDEX
#define SO_BINDTOIFINDEX 62
#endif

static int install(void) {
  struct sock_filter filter[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 2, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socketpair, 1, 0),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0])),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 3, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET, 2, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_INET6, 1, 0),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (EAFNOSUPPORT & SECCOMP_RET_DATA)),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog program = {.len = sizeof(filter) / sizeof(filter[0]), .filter = filter};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -1;
  return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program);
}

static void check(const char *name) {
  unsigned index = if_nametoindex(name);
  int flagsResult = -1, flagsUp = 0, probe = -1, probeErrno = 0;
  int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (fd >= 0) {
    struct ifreq request;
    memset(&request, 0, sizeof request);
    strncpy(request.ifr_name, name, IFNAMSIZ - 1);
    flagsResult = ioctl(fd, SIOCGIFFLAGS, &request);
    flagsUp = flagsResult == 0 && (request.ifr_flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING);
    close(fd);
  }
  fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd >= 0 && index > 0) {
    int value = (int)index;
    probe = setsockopt(fd, SOL_SOCKET, SO_BINDTOIFINDEX, &value, sizeof value);
    probeErrno = probe == 0 ? 0 : errno;
  }
  if (fd >= 0) close(fd);
  printf("  %s: if_nametoindex %s, SIOCGIFFLAGS %s (up and running: %s), SO_BINDTOIFINDEX %s\n",
         strcmp(name, "lo") == 0 ? "loopback" : "the non-loopback interface",
         index > 0 ? "ok" : "failed", flagsResult == 0 ? "ok" : "failed", flagsUp ? "yes" : "no",
         probe == 0 ? "accepted" : strerror(probeErrno));
}

int main(int argc, char **argv) {
  if (install() != 0) {
    perror("seccomp");
    return 2;
  }
  int netlink = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, 0);
  printf("filter installed: socket(AF_NETLINK) %s\n",
         netlink >= 0 ? "SUCCEEDED (filter not active)" : strerror(errno));
  struct ifaddrs *list = NULL;
  int result = getifaddrs(&list);
  printf("getifaddrs: %s\n", result == 0 ? "succeeded" : strerror(errno));
  if (list) freeifaddrs(list);
  check("lo");
  check("eth0");
  fflush(stdout);
  if (argc > 1) {
    execvp(argv[1], argv + 1);
    perror("exec");
    return 2;
  }
  return 0;
}
