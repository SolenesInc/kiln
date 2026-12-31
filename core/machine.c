// What kiln needs from the system and Blood's std does not have.
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __APPLE__
#include <crt_externs.h>
#else
extern char **environ;
#endif

static char **kiln_environ(void) {
#ifdef __APPLE__
    char ***ep = _NSGetEnviron();
    return ep ? *ep : NULL;
#else
    return environ;
#endif
}

// Turns this process into another program, as a shell's exec does. Blood's std starts children only, and a
// child would hide signals and the terminal from whoever started cargo.
// args holds strings that each end with a zero byte. Returns only when it failed, with errno.
int kiln_become(const unsigned char *args, size_t len) {
    size_t count = 0;
    for (size_t i = 0; i < len; i++) count += args[i] == 0;
    if (count == 0 || args[len - 1] != 0) return EINVAL;
    char **argv = calloc(count + 1, sizeof(char *));
    if (!argv) return ENOMEM;
    size_t at = 0;
    for (size_t i = 0; i < count; i++) {
        argv[i] = strdup((const char *)args + at);
        if (!argv[i]) {
            for (size_t j = 0; j < i; j++) free(argv[j]);
            free(argv);
            return ENOMEM;
        }
        at += strlen(argv[i]) + 1;
    }
    execvp(argv[0], argv);
    int err = errno;
    for (size_t i = 0; i < count; i++) free(argv[i]);
    free(argv);
    return err;
}

static int exec_with_envp(char *const *argv, char *const *envp) {
    if (strchr(argv[0], '/') != NULL) {
        execve(argv[0], argv, envp);
        return errno;
    }
    const char *path = NULL;
    for (size_t i = 0; envp[i] != NULL; i++) {
        if (strncmp(envp[i], "PATH=", 5) == 0) {
            path = envp[i] + 5;
            break;
        }
    }
    if (!path) path = "/bin:/usr/bin";
    size_t prog_len = strlen(argv[0]);
    int saved_eacces = 0;
    const char *p = path;
    for (;;) {
        const char *colon = strchr(p, ':');
        size_t dir_len = colon ? (size_t)(colon - p) : strlen(p);
        size_t prefix_len = dir_len == 0 ? 1 : dir_len;
        char *candidate = malloc(prefix_len + 1 + prog_len + 1);
        if (!candidate) return ENOMEM;
        if (dir_len == 0) {
            candidate[0] = '.';
        } else {
            memcpy(candidate, p, dir_len);
        }
        candidate[prefix_len] = '/';
        memcpy(candidate + prefix_len + 1, argv[0], prog_len + 1);
        execve(candidate, argv, envp);
        int err = errno;
        free(candidate);
        if (err == EACCES) {
            saved_eacces = 1;
        } else if (err != ENOENT && err != ENOTDIR) {
            return err;
        }
        if (!colon) break;
        p = colon + 1;
    }
    return saved_eacces ? EACCES : ENOENT;
}

// Turns this process into another program with optional KEY=VALUE overlays (`env`) and optional
// variable names to remove (`unset`), without mutating global environ or exposing values in argv.
// Each buffer holds strings terminated by a zero byte (env_len / unset_len may be 0). Returns only on failure.
int kiln_become_env_mod(
    const unsigned char *args, size_t args_len,
    const unsigned char *env, size_t env_len,
    const unsigned char *unset, size_t unset_len
) {
    if (args_len == 0 || args[args_len - 1] != 0) return EINVAL;
    size_t arg_count = 0;
    for (size_t i = 0; i < args_len; i++) arg_count += args[i] == 0;
    if (arg_count == 0) return EINVAL;

    size_t env_count = 0;
    if (env_len > 0) {
        if (env[env_len - 1] != 0) return EINVAL;
        size_t at = 0;
        while (at < env_len) {
            const char *entry = (const char *)env + at;
            size_t slen = strlen(entry);
            const char *eq = memchr(entry, '=', slen);
            if (!eq || eq == entry) return EINVAL;
            env_count++;
            at += slen + 1;
        }
    }

    size_t unset_count = 0;
    if (unset_len > 0) {
        if (unset[unset_len - 1] != 0) return EINVAL;
        size_t at = 0;
        while (at < unset_len) {
            const char *name = (const char *)unset + at;
            size_t slen = strlen(name);
            if (slen == 0 || memchr(name, '=', slen) != NULL) return EINVAL;
            unset_count++;
            at += slen + 1;
        }
    }

    char **argv = calloc(arg_count + 1, sizeof(char *));
    if (!argv) return ENOMEM;
    size_t at = 0;
    for (size_t i = 0; i < arg_count; i++) {
        argv[i] = strdup((const char *)args + at);
        if (!argv[i]) {
            for (size_t j = 0; j < i; j++) free(argv[j]);
            free(argv);
            return ENOMEM;
        }
        at += strlen(argv[i]) + 1;
    }

    char **base = kiln_environ();
    size_t base_count = 0;
    if (base) {
        while (base[base_count] != NULL) base_count++;
    }
    char **envp = calloc(base_count + env_count + 1, sizeof(char *));
    char **owned_env = calloc(env_count + 1, sizeof(char *));
    if (!envp || !owned_env) {
        free(envp);
        free(owned_env);
        for (size_t i = 0; i < arg_count; i++) free(argv[i]);
        free(argv);
        return ENOMEM;
    }
    size_t envp_len = 0;
    for (size_t i = 0; i < base_count; i++) {
        int drop = 0;
        size_t uat = 0;
        for (size_t u = 0; u < unset_count; u++) {
            const char *name = (const char *)unset + uat;
            size_t nlen = strlen(name);
            if (strncmp(base[i], name, nlen) == 0 && base[i][nlen] == '=') {
                drop = 1;
                break;
            }
            uat += nlen + 1;
        }
        if (!drop) envp[envp_len++] = base[i];
    }

    at = 0;
    for (size_t i = 0; i < env_count; i++) {
        const char *entry = (const char *)env + at;
        size_t slen = strlen(entry);
        owned_env[i] = strdup(entry);
        if (!owned_env[i]) {
            for (size_t j = 0; j < i; j++) free(owned_env[j]);
            free(owned_env);
            free(envp);
            for (size_t j = 0; j < arg_count; j++) free(argv[j]);
            free(argv);
            return ENOMEM;
        }
        size_t key_len = (size_t)(strchr(entry, '=') - entry);
        size_t replaced = 0;
        size_t write_idx = 0;
        for (size_t j = 0; j < envp_len; j++) {
            if (strncmp(envp[j], entry, key_len) == 0 && envp[j][key_len] == '=') {
                if (!replaced) {
                    envp[write_idx++] = owned_env[i];
                    replaced = 1;
                }
            } else {
                envp[write_idx++] = envp[j];
            }
        }
        envp_len = write_idx;
        if (!replaced) envp[envp_len++] = owned_env[i];
        at += slen + 1;
    }
    envp[envp_len] = NULL;

    int err = exec_with_envp(argv, envp);
    for (size_t i = 0; i < env_count; i++) free(owned_env[i]);
    free(owned_env);
    free(envp);
    for (size_t i = 0; i < arg_count; i++) free(argv[i]);
    free(argv);
    return err;
}

int kiln_become_env(const unsigned char *args, size_t args_len, const unsigned char *env, size_t env_len) {
    return kiln_become_env_mod(args, args_len, env, env_len, NULL, 0);
}

int kiln_become_unset(const unsigned char *args, size_t args_len, const unsigned char *unset, size_t unset_len) {
    return kiln_become_env_mod(args, args_len, NULL, 0, unset, unset_len);
}

// How many processes wanted a core over the last minute, and how many cores there are.
double kiln_load(void) {
    double one = 0;
    return getloadavg(&one, 1) == 1 ? one : 0;
}

uint32_t kiln_cores(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (uint32_t)n : 1;
}

// Returns the host-byte-order IPv4 address of an active point-to-point tailnet interface
// (100.64.0.0/10 with IFF_UP and IFF_POINTOPOINT), or 0 when none is up in this network namespace.
// Requiring IFF_POINTOPOINT avoids mistaking an ISP's CGNAT Ethernet/Wi-Fi address for a tailnet.
uint32_t kiln_tailnet_ipv4(void) {
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0) return 0;
    uint32_t found = 0;
    for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr) continue;
        if ((ifa->ifa_flags & (IFF_UP | IFF_POINTOPOINT)) != (IFF_UP | IFF_POINTOPOINT)) continue;
        if (ifa->ifa_addr->sa_family != AF_INET) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        uint32_t ip = ntohl(sin->sin_addr.s_addr);
        if ((ip >> 24) == 100 && ((ip >> 16) & 0xC0) == 64) {
            found = ip;
            break;
        }
    }
    freeifaddrs(ifaddr);
    return found;
}
