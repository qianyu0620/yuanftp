#include "cshim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int yuan_set_nonblocking(int fd, int nonblocking) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -errno;
    if (nonblocking) {
        flags |= O_NONBLOCK;
    } else {
        flags &= ~O_NONBLOCK;
    }
    if (fcntl(fd, F_SETFL, flags) < 0) return -errno;
    return 0;
}

int yuan_poll_fd(int fd, int for_write, int timeout_ms) {
    struct pollfd pfd;
    memset(&pfd, 0, sizeof(pfd));
    pfd.fd = fd;
    pfd.events = for_write ? POLLOUT : POLLIN;
    while (1) {
        int r = poll(&pfd, 1, timeout_ms);
        if (r < 0 && errno == EINTR) continue;
        return r;
    }
}

int yuan_get_peer_ip(int fd, char *buf, size_t len) {
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    if (getpeername(fd, (struct sockaddr *)&ss, &slen) != 0) return -errno;
    if (ss.ss_family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
        return inet_ntop(AF_INET, &sin->sin_addr, buf, (socklen_t)len) ? 0 : -errno;
    } else if (ss.ss_family == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
        return inet_ntop(AF_INET6, &sin6->sin6_addr, buf, (socklen_t)len) ? 0 : -errno;
    }
    return -EAFNOSUPPORT;
}

int yuan_get_local_ip(int fd, char *buf, size_t len) {
    struct sockaddr_storage ss;
    socklen_t slen = sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &slen) != 0) return -errno;
    if (ss.ss_family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
        return inet_ntop(AF_INET, &sin->sin_addr, buf, (socklen_t)len) ? 0 : -errno;
    } else if (ss.ss_family == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
        return inet_ntop(AF_INET6, &sin6->sin6_addr, buf, (socklen_t)len) ? 0 : -errno;
    }
    return -EAFNOSUPPORT;
}

int yuan_tcp_connect_cancellable(
    const char *host,
    uint16_t port,
    int timeout_ms,
    char *peer_ip_out,
    size_t peer_ip_len,
    yuan_cancel_check_fn is_cancelled,
    void *cancel_ctx
) {
    if (!host) return -EINVAL;
    if (is_cancelled && is_cancelled(cancel_ctx)) return -ECANCELED;

    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned int)port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai != 0 || !res) {
        return -EHOSTUNREACH;
    }

    int last_err = -ECONNREFUSED;
    int connected_fd = -1;

    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        if (is_cancelled && is_cancelled(cancel_ctx)) {
            freeaddrinfo(res);
            return -ECANCELED;
        }
        int fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) {
            last_err = -errno;
            continue;
        }
        int nosig = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
        yuan_set_nonblocking(fd, 1);

        int cr = connect(fd, p->ai_addr, p->ai_addrlen);
        if (cr == 0) {
            connected_fd = fd;
            break;
        }
        if (errno == EINPROGRESS) {
            int remaining = timeout_ms > 0 ? timeout_ms : 0;
            int pr = 0;
            while (remaining > 0) {
                if (is_cancelled && is_cancelled(cancel_ctx)) {
                    close(fd);
                    freeaddrinfo(res);
                    return -ECANCELED;
                }
                int slice = remaining < 50 ? remaining : 50;
                pr = yuan_poll_fd(fd, 1, slice);
                if (is_cancelled && is_cancelled(cancel_ctx)) {
                    close(fd);
                    freeaddrinfo(res);
                    return -ECANCELED;
                }
                if (pr != 0) break;
                remaining -= slice;
            }
            if (pr > 0) {
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) == 0 && so_err == 0) {
                    connected_fd = fd;
                    break;
                } else {
                    last_err = so_err ? -so_err : -ECONNREFUSED;
                }
            } else if (pr == 0) {
                last_err = -ETIMEDOUT;
            } else {
                last_err = -errno;
            }
        } else {
            last_err = -errno;
        }
        close(fd);
    }

    freeaddrinfo(res);
    if (connected_fd >= 0) {
        if (peer_ip_out && peer_ip_len > 0) {
            yuan_get_peer_ip(connected_fd, peer_ip_out, peer_ip_len);
        }
        return connected_fd;
    }
    return last_err;
}

int yuan_tcp_connect(const char *host, uint16_t port, int timeout_ms, char *peer_ip_out, size_t peer_ip_len) {
    return yuan_tcp_connect_cancellable(host, port, timeout_ms, peer_ip_out, peer_ip_len, NULL, NULL);
}

int yuan_tcp_listen(const char *bind_ip, uint16_t *port_out) {
    int is_ipv6 = (bind_ip != NULL && strchr(bind_ip, ':') != NULL);
    int fd;
    if (is_ipv6) {
        struct sockaddr_in6 sin6;
        memset(&sin6, 0, sizeof(sin6));
        sin6.sin6_family = AF_INET6;
        sin6.sin6_port = 0;
        char addr_buf[INET6_ADDRSTRLEN];
        const char *ip_str = bind_ip;
        const char *pct = strchr(bind_ip, '%');
        if (pct) {
            size_t len = (size_t)(pct - bind_ip);
            if (len < sizeof(addr_buf)) {
                memcpy(addr_buf, bind_ip, len);
                addr_buf[len] = '\0';
                ip_str = addr_buf;
            }
        }
        if (inet_pton(AF_INET6, ip_str, &sin6.sin6_addr) != 1) {
            sin6.sin6_addr = in6addr_any;
        }
        fd = socket(AF_INET6, SOCK_STREAM, 0);
        if (fd < 0) return -errno;
        int reuse = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
        int nosig = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
        int v6only = 1;
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
        yuan_set_nonblocking(fd, 1);
        if (bind(fd, (struct sockaddr *)&sin6, sizeof(sin6)) != 0) {
            int e = errno;
            close(fd);
            return -e;
        }
        if (listen(fd, 1) != 0) {
            int e = errno;
            close(fd);
            return -e;
        }
        socklen_t len = sizeof(sin6);
        if (getsockname(fd, (struct sockaddr *)&sin6, &len) != 0) {
            int e = errno;
            close(fd);
            return -e;
        }
        if (port_out) *port_out = ntohs(sin6.sin6_port);
        return fd;
    }

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = 0;
    if (bind_ip && strlen(bind_ip) > 0 && inet_pton(AF_INET, bind_ip, &sin.sin_addr) == 1) {
        // bound to specific local IP
    } else {
        sin.sin_addr.s_addr = htonl(INADDR_ANY);
    }

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -errno;
    int reuse = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    int nosig = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
    yuan_set_nonblocking(fd, 1);

    if (bind(fd, (struct sockaddr *)&sin, sizeof(sin)) != 0) {
        int e = errno;
        close(fd);
        return -e;
    }
    if (listen(fd, 1) != 0) {
        int e = errno;
        close(fd);
        return -e;
    }
    socklen_t len = sizeof(sin);
    if (getsockname(fd, (struct sockaddr *)&sin, &len) != 0) {
        int e = errno;
        close(fd);
        return -e;
    }
    if (port_out) *port_out = ntohs(sin.sin_port);
    return fd;
}

int yuan_tcp_accept_cancellable(int listen_fd, int timeout_ms, yuan_cancel_check_fn is_cancelled, void *cancel_ctx) {
    int left = timeout_ms;
    while (left > 0) {
        if (is_cancelled && is_cancelled(cancel_ctx)) return -ECANCELED;
        int slice = left > 50 ? 50 : left;
        int pr = yuan_poll_fd(listen_fd, 0, slice);
        if (is_cancelled && is_cancelled(cancel_ctx)) return -ECANCELED;
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (pr > 0) {
            int fd;
            do {
                struct sockaddr_storage ss;
                socklen_t slen = sizeof(ss);
                fd = accept(listen_fd, (struct sockaddr *)&ss, &slen);
            } while (fd < 0 && errno == EINTR);
            if (fd < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED) {
                    left -= slice;
                    continue;
                }
                return -errno;
            }
            int nosig = 1;
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
            yuan_set_nonblocking(fd, 1);
            return fd;
        }
        left -= slice;
    }
    return -ETIMEDOUT;
}

int yuan_tcp_accept(int listen_fd, int timeout_ms) {
    return yuan_tcp_accept_cancellable(listen_fd, timeout_ms, NULL, NULL);
}

void yuan_ssl_last_error(char *buf, size_t len) {
    if (!buf || len == 0) return;
    unsigned long err = ERR_get_error();
    if (err == 0) {
        strncpy(buf, "Unknown TLS error", len - 1);
        buf[len - 1] = '\0';
        return;
    }
    ERR_error_string_n(err, buf, len);
}

static int yuan_trust_all_cb(int preverify_ok, X509_STORE_CTX *ctx) {
    (void)preverify_ok;
    (void)ctx;
    return 1;
}

void yuan_ssl_ctx_configure(SSL_CTX *ctx, int trust_all) {
    if (!ctx) return;
    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_CLIENT);
    SSL_CTX_set_default_verify_paths(ctx);
    if (trust_all) {
        SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, yuan_trust_all_cb);
    } else {
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    }
}

int yuan_ssl_set_sni(SSL *ssl, const char *hostname) {
    if (!ssl || !hostname) return 0;
    struct in_addr addr4;
    struct in6_addr addr6;
    if (inet_pton(AF_INET, hostname, &addr4) == 1 || inet_pton(AF_INET6, hostname, &addr6) == 1) {
        return 1;
    }
    return (int)SSL_set_tlsext_host_name(ssl, hostname);
}

int yuan_ssl_set_hostname_verify(SSL *ssl, const char *hostname, int trust_all) {
    if (!ssl) return 0;
    if (trust_all) return 1;
    if (!hostname || hostname[0] == '\0') return 0;
    X509_VERIFY_PARAM *param = SSL_get0_param(ssl);
    if (!param) return 0;
    struct in_addr addr4;
    struct in6_addr addr6;
    if (inet_pton(AF_INET, hostname, &addr4) == 1 || inet_pton(AF_INET6, hostname, &addr6) == 1) {
        return X509_VERIFY_PARAM_set1_ip_asc(param, hostname) == 1 ? 1 : 0;
    }
    return X509_VERIFY_PARAM_set1_host(param, hostname, 0) == 1 ? 1 : 0;
}

typedef struct {
    const char *password;
    int attempts;
} yuan_kbdint_ctx_t;

static void yuan_kbdint_callback(
    const char *name,
    int name_len,
    const char *instruction,
    int instruction_len,
    int num_prompts,
    const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts,
    LIBSSH2_USERAUTH_KBDINT_RESPONSE *responses,
    void **abstract
) {
    (void)name;
    (void)name_len;
    (void)instruction;
    (void)instruction_len;
    if (!abstract || !*abstract) return;
    yuan_kbdint_ctx_t *ctx = (yuan_kbdint_ctx_t *)(*abstract);
    if (ctx->attempts > 0) {
        for (int i = 0; i < num_prompts; i++) {
            responses[i].text = NULL;
            responses[i].length = 0;
        }
        return;
    }
    ctx->attempts++;
    for (int i = 0; i < num_prompts; i++) {
        if (ctx->password && prompts && prompts[i].echo == 0) {
            char *dup = strdup(ctx->password);
            if (dup) {
                responses[i].text = dup;
                responses[i].length = (unsigned int)strlen(ctx->password);
            } else {
                responses[i].text = NULL;
                responses[i].length = 0;
            }
        } else {
            responses[i].text = NULL;
            responses[i].length = 0;
        }
    }
}

int yuan_libssh2_kbdint_auth(LIBSSH2_SESSION *session, const char *username, const char *password) {
    yuan_kbdint_ctx_t ctx;
    ctx.password = password ? password : "";
    ctx.attempts = 0;
    void **abs = libssh2_session_abstract(session);
    void *saved = abs ? *abs : NULL;
    if (abs) *abs = &ctx;
    int rc = libssh2_userauth_keyboard_interactive_ex(
        session,
        username,
        (unsigned int)strlen(username),
        yuan_kbdint_callback
    );
    if (abs) *abs = saved;
    return rc;
}

int yuan_udp_socket(int timeout_ms, int ipv6) {
    int family = ipv6 ? AF_INET6 : AF_INET;
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd < 0) return -errno;
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    yuan_set_nonblocking(fd, 1);
    return fd;
}

int yuan_resolve_udp(const char *host, uint16_t port, struct sockaddr_storage *out_addr, socklen_t *out_len, int *out_family) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", (unsigned int)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    struct addrinfo *res = NULL;
    int r = getaddrinfo(host, port_str, &hints, &res);
    if (r != 0 || !res) return -EHOSTUNREACH;
    memcpy(out_addr, res->ai_addr, res->ai_addrlen);
    *out_len = res->ai_addrlen;
    if (out_family) *out_family = res->ai_family;
    freeaddrinfo(res);
    return 0;
}

ssize_t yuan_udp_send(int fd, const void *buf, size_t len, const struct sockaddr *addr, socklen_t addr_len) {
    return sendto(fd, buf, len, 0, addr, addr_len);
}

ssize_t yuan_udp_recv(int fd, void *buf, size_t len, struct sockaddr_storage *from_addr, socklen_t *from_len) {
    return recvfrom(fd, buf, len, 0, (struct sockaddr *)from_addr, from_len);
}

uint16_t yuan_sockaddr_port(const struct sockaddr *addr) {
    if (addr->sa_family == AF_INET) {
        return ntohs(((const struct sockaddr_in *)addr)->sin_port);
    } else if (addr->sa_family == AF_INET6) {
        return ntohs(((const struct sockaddr_in6 *)addr)->sin6_port);
    }
    return 0;
}

void yuan_sockaddr_set_port(struct sockaddr *addr, uint16_t port) {
    if (addr->sa_family == AF_INET) {
        ((struct sockaddr_in *)addr)->sin_port = htons(port);
    } else if (addr->sa_family == AF_INET6) {
        ((struct sockaddr_in6 *)addr)->sin6_port = htons(port);
    }
}
