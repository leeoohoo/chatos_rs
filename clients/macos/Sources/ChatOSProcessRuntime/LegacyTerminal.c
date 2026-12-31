#include "ChatOSProcessRuntime.h"

#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <uuid/uuid.h>

static int owned(pid_t pid, struct proc_bsdinfo *info) {
    return pid > 1 && pid != getpid() &&
        proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info)) == sizeof(*info) &&
        info->pbi_uid == geteuid() && info->pbi_ruid == getuid();
}

int chatos_orphan_groups(pid_t *leaders, int capacity) {
    if (!leaders || capacity <= 0 || capacity > 65536) return -1;
    int bytes = proc_listpids(PROC_PPID_ONLY, 1, leaders, capacity * sizeof(pid_t));
    if (bytes <= 0 || bytes >= capacity * (int)sizeof(pid_t)) return -1;
    int count = 0;
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        struct proc_bsdinfo info;
        if (owned(leaders[i], &info) && info.pbi_ppid == 1 && info.pbi_pgid == info.pbi_pid)
            leaders[count++] = leaders[i];
    }
    return count;
}

static int matches_executable(pid_t pid, const char *expected) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) return 0;
    if (expected[0] == '/') return strcmp(path, expected) == 0;
    const char *name = strrchr(path, '/');
    if (!name) return 0;
    if (strcmp(name + 1, expected) == 0) return 1;
    // Apple's python3 launcher execs the Python framework binary.
    return strcmp(expected, "python3") == 0 && strcmp(name, "/Python") == 0 &&
        strstr(path, "/Python3.framework/Versions/") &&
        strstr(path, "/Resources/Python.app/Contents/MacOS/Python");
}

static int matches_arguments(char *buffer, size_t size, const char *home, const char *digest) {
    if (size <= sizeof(int)) return 0;
    int argc;
    memcpy(&argc, buffer, sizeof(argc));
    char *end = buffer + size, *p = buffer + sizeof(argc);
    if (argc < 1 || argc > 65536) return 0;
    // KERN_PROCARGS2: argc, executable path, alignment padding, argv, environment.
    while (p < end && *p) p++;
    while (p < end && !*p) p++;
    char *arguments = NULL;
    for (int i = 0; i < argc; i++) {
        char *nul = memchr(p, 0, end - p);
        if (!nul) return 0;
        p = nul + 1;
        if (i == 0) arguments = p;
    }
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(arguments, (CC_LONG)(p - arguments), hash);
    const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < sizeof(hash); i++) {
        if (digest[i*2] != hex[hash[i] >> 4] || digest[i*2+1] != hex[hash[i] & 15]) return 0;
    }

    // Inspect only ChatOS's per-project HOME and randomized sandbox marker.
    int project = 0, scratch = 0;
    while (p < end && *p) {
        char *nul = memchr(p, 0, end - p);
        if (!nul) return 0;
        if (strncmp(p, "HOME=", 5) == 0) {
            project = strcmp(p + 5, home) == 0 ||
                (strncmp(p + 5, home, strlen(home)) == 0 && strcmp(p + 5 + strlen(home), "-read") == 0);
        }
        if (strncmp(p, "ZDOTDIR=/", 9) == 0) {
            const char *last = strrchr(p, '/');
            uuid_t id;
            const char *prefix = "/chatos-terminal-";
            scratch = strncmp(last, prefix, strlen(prefix)) == 0 && uuid_parse(last + strlen(prefix), id) == 0;
        }
        p = nul + 1;
    }
    return project && scratch;
}

int chatos_matches_legacy_terminal(pid_t leader, const char *home, const char *directory,
                                   const char *executable, const char *arguments_sha256) {
    struct proc_bsdinfo info;
    if (!home || !directory || !executable || !arguments_sha256 || strlen(arguments_sha256) != 64 ||
        !owned(leader, &info) || info.pbi_ppid != 1 || info.pbi_pgid != info.pbi_pid ||
        !matches_executable(leader, executable)) return 0;
    struct proc_vnodepathinfo paths;
    if (proc_pidinfo(leader, PROC_PIDVNODEPATHINFO, 0, &paths, sizeof(paths)) != sizeof(paths)) return 0;
    const char *cwd = paths.pvi_cdir.vip_path;
    size_t length = strlen(directory);
    if (!length || strncmp(cwd, directory, length) != 0 || (cwd[length] && cwd[length] != '/')) return 0;

    int mib[3] = {CTL_KERN, KERN_PROCARGS2, leader};
    size_t capacity = 1024 * 1024, size = capacity;
    char *buffer = malloc(capacity);
    if (!buffer) return 0;
    int matches = sysctl(mib, 3, buffer, &size, NULL, 0) == 0 && size <= capacity &&
        matches_arguments(buffer, size, home, arguments_sha256);
    memset_s(buffer, capacity, 0, capacity);
    free(buffer);
    return matches;
}

static int append_listeners(pid_t pid, uint16_t *ports, int capacity, int count) {
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0 || bytes > 1024 * 1024) return -1;
    int size = bytes + 32 * sizeof(struct proc_fdinfo);
    struct proc_fdinfo *fds = malloc(size);
    if (!fds) return -1;
    bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);
    if (bytes <= 0 || bytes >= size) { free(fds); return -1; }
    for (int i = 0; i < bytes / (int)sizeof(*fds); i++) {
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        struct socket_fdinfo socket;
        if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) != sizeof(socket)) {
            count = -1;
            break;
        }
        struct tcp_sockinfo *tcp = &socket.psi.soi_proto.pri_tcp;
        if (socket.psi.soi_kind != SOCKINFO_TCP || tcp->tcpsi_state != TSI_S_LISTEN) continue;
        if (count == capacity) { count = -1; break; }
        ports[count++] = ntohs((uint16_t)tcp->tcpsi_ini.insi_lport);
    }
    free(fds);
    return count;
}

int chatos_terminal_group_ports(pid_t leader, uint16_t *ports, int capacity, int *members) {
    if (leader <= 1 || !ports || capacity <= 0 || !members) return -1;
    pid_t pids[256], parents[256];
    int bytes = proc_listpids(PROC_PGRP_ONLY, leader, pids, sizeof(pids));
    if (bytes <= 0 || bytes >= (int)sizeof(pids)) return -1;
    int n = bytes / (int)sizeof(pid_t);
    int found = 0;
    for (int i = 0; i < n; i++) {
        struct proc_bsdinfo info;
        if (!owned(pids[i], &info) || info.pbi_pgid != (uint32_t)leader) return -1;
        parents[i] = (pid_t)info.pbi_ppid;
        if (pids[i] == leader && parents[i] == 1) found = 1;
    }
    if (!found) return -1;
    int count = 0;
    for (int i = 0; i < n; i++) {
        // A matching port or group id alone does not prove descent.
        pid_t ancestor = pids[i];
        for (int depth = 0; ancestor != leader && depth < n; depth++) {
            int j = 0;
            while (j < n && pids[j] != ancestor) j++;
            if (j == n) return -1;
            ancestor = parents[j];
        }
        if (ancestor != leader) return -1;
        count = append_listeners(pids[i], ports, capacity, count);
        if (count < 0) return -1;
    }
    *members = n;
    return count;
}
