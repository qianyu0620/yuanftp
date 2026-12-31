#ifndef YUANFTP_CSHIM_H
#define YUANFTP_CSHIM_H

#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/pem.h>

#include <libssh2.h>
#include <libssh2_sftp.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int (*yuan_cancel_check_fn)(void *ctx);

/// Opens a non-blocking TCP connection with timeout (in milliseconds) and optional cancel polling.
/// Returns socket fd >= 0 on success, -ECANCELED if cancelled, or negative errno on failure.
int yuan_tcp_connect_cancellable(
    const char *host,
    uint16_t port,
    int timeout_ms,
    char *peer_ip_out,
    size_t peer_ip_len,
    yuan_cancel_check_fn is_cancelled,
    void *cancel_ctx
);

/// Opens a non-blocking TCP connection with timeout (in milliseconds).
/// Returns socket fd >= 0 on success, or negative errno on failure.
int yuan_tcp_connect(const char *host, uint16_t port, int timeout_ms, char *peer_ip_out, size_t peer_ip_len);

/// Creates a listening TCP socket bound to an ephemeral port on the local interface address.
/// Returns listen fd >= 0 on success, or negative errno on failure.
int yuan_tcp_listen(const char *bind_ip, uint16_t *port_out);

/// Accepts an incoming TCP connection with timeout (in milliseconds) and optional cancel polling.
/// Returns accepted socket fd >= 0, -ECANCELED if cancelled, or negative errno on failure.
int yuan_tcp_accept_cancellable(int listen_fd, int timeout_ms, yuan_cancel_check_fn is_cancelled, void *cancel_ctx);

/// Accepts an incoming TCP connection with timeout (in milliseconds).
int yuan_tcp_accept(int listen_fd, int timeout_ms);

/// Waits for fd readability or writability with timeout (in milliseconds).
/// Returns > 0 if ready, 0 on timeout, < 0 on error.
int yuan_poll_fd(int fd, int for_write, int timeout_ms);

/// Returns peer IPv4/IPv6 string for a connected socket.
int yuan_get_peer_ip(int fd, char *buf, size_t len);

/// Returns local IPv4/IPv6 string for a connected socket.
int yuan_get_local_ip(int fd, char *buf, size_t len);

/// Helper to call fcntl(fd, F_SETFL, ...) cleanly from Swift.
int yuan_set_nonblocking(int fd, int nonblocking);

/// Helper to read latest OpenSSL error string.
void yuan_ssl_last_error(char *buf, size_t len);

/// Sets OpenSSL verify callback to trust self-signed certs if trust_all != 0.
void yuan_ssl_ctx_configure(SSL_CTX *ctx, int trust_all);

/// Sets SNI hostname on SSL handle.
int yuan_ssl_set_sni(SSL *ssl, const char *hostname);

/// Configures OpenSSL hostname or IP certificate verification when trust_all == 0.
/// Returns 1 on success, 0 on failure.
int yuan_ssl_set_hostname_verify(SSL *ssl, const char *hostname, int trust_all);

/// Helper for libssh2 keyboard-interactive auth using a stored password.
int yuan_libssh2_kbdint_auth(LIBSSH2_SESSION *session, const char *username, const char *password);

/// Helper to create a UDP socket configured with receive timeout.
int yuan_udp_socket(int timeout_ms, int ipv6);

/// Helper to send UDP datagram to host/port.
ssize_t yuan_udp_send(int fd, const void *buf, size_t len, const struct sockaddr *addr, socklen_t addr_len);

/// Helper to receive UDP datagram and capture sender address.
ssize_t yuan_udp_recv(int fd, void *buf, size_t len, struct sockaddr_storage *from_addr, socklen_t *from_len);

/// Resolve UDP address.
int yuan_resolve_udp(const char *host, uint16_t port, struct sockaddr_storage *out_addr, socklen_t *out_len, int *out_family);

/// Gets port from sockaddr.
uint16_t yuan_sockaddr_port(const struct sockaddr *addr);

/// Sets port on sockaddr.
void yuan_sockaddr_set_port(struct sockaddr *addr, uint16_t port);

/* ============================================================================
 * YFL4 High-Speed Local File Index & Search Engine
 * ============================================================================ */

#define YFL4_MAGIC 0x344C4659u /* "YFL4" little-endian */
#define YFL4_VERSION 4u

#define YFL4_HDR_FLAG_SHOW_HIDDEN (1u << 0)
#define YFL4_HDR_FLAG_COMPLETED   (1u << 1)

#define YFL4_FLAG_IS_DIR    (1u << 0)
#define YFL4_FLAG_IS_HIDDEN (1u << 1)
#define YFL4_FLAG_NON_ASCII (1u << 2)
#define YFL4_FLAG_IS_BUNDLE (1u << 3)

/// 80-byte naturally aligned binary header for zero-copy mmap `local_index_v4.bin`.
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t flags;
    uint32_t reserved0;
    double   lastUpdatedAt;
    uint32_t dirCount;
    uint32_t entryCount;
    uint64_t dirOffsetsOff; /* (dirCount + 1) * sizeof(uint64_t) */
    uint64_t dirArenaOff;   /* dirArenaLen bytes of UTF-8 directory paths */
    uint64_t dirArenaLen;
    uint64_t entriesOff;    /* entryCount * sizeof(YFL4Entry) */
    uint64_t nameArenaOff;  /* nameArenaLen bytes of UTF-8 entry names */
    uint64_t nameArenaLen;
    uint64_t totalFileSize;
} YFL4Header;

/// 12-byte packed entry record referencing contiguous UTF-8 arenas.
typedef struct {
    uint32_t parentIdx;
    uint32_t nameOff;
    uint16_t nameLen;
    uint8_t  flags;
    uint8_t  reserved;
} YFL4Entry;

/// Heap-owned YFL4 binary blob returned by crawl/merge/build functions.
typedef struct {
    uint8_t  *data;
    size_t    size;
    uint32_t  dirCount;
    uint32_t  entryCount;
    int       wasCancelled;
} YFL4RawBuffer;

/// Single search result index into a YFL4 binary blob.
typedef struct {
    uint32_t entryIdx;
    int32_t  score;
    uint8_t  inPreferred;
    uint8_t  needsPinyinCheck;
    uint16_t reserved;
} YFL4SearchHit;

typedef int (*yfl4_cancel_fn)(void *ctx);
typedef void (*yfl4_progress_fn)(uint64_t scanned_count, const char *current_path, void *ctx);

/// Crawls `root_path` in parallel using macOS `getattrlistbulk(2)` with IOPOL_THROTTLE.
/// Writes a contiguous valid YFL4 blob into `out_buf`. Returns 0 on success, negative errno on error.
int yuan_yfl4_crawl_root(
    const char *root_path,
    int show_hidden,
    int worker_count,
    const char *const *excluded_prefixes,
    size_t excluded_count,
    yfl4_cancel_fn is_cancelled,
    yfl4_progress_fn on_progress,
    void *ctx,
    YFL4RawBuffer *out_buf
);

/// Merges multiple YFL4 blobs into one contiguous, directory-deduplicated YFL4 blob.
/// Returns 0 on success, negative errno on error.
int yuan_yfl4_merge_blobs(
    const uint8_t *const *blobs,
    const size_t *sizes,
    size_t count,
    int show_hidden,
    int is_completed,
    double last_updated_at,
    YFL4RawBuffer *out_buf
);

/// Releases heap memory owned by `buf` and zeroes the struct.
void yuan_yfl4_free_buffer(YFL4RawBuffer *buf);

/// Strictly validates magic, version, section bounds, and overflow safety of a YFL4 blob.
/// Returns 0 if valid, -1 if invalid or truncated.
int yuan_yfl4_validate_blob(const uint8_t *data, size_t size, YFL4Header *out_header);

/// Contiguous ASCII-folded C scan over a validated YFL4 blob.
/// Returns the number of direct hits written to `out_hits`.
/// Also populates `out_pinyin_candidates` with non-ASCII entry indices for lazy Pinyin evaluation.
size_t yuan_yfl4_search(
    const uint8_t *blob,
    size_t blob_size,
    const char *const *tokens,
    const size_t *token_lens,
    const uint8_t *token_is_ascii_alpha,
    size_t token_count,
    const char *preferred_root,
    size_t preferred_root_len,
    int show_hidden,
    YFL4SearchHit *out_hits,
    size_t max_hits,
    uint32_t *out_pinyin_candidates,
    size_t max_pinyin_candidates,
    size_t *out_pinyin_count
);

/// Writes `data[0..size]` to a temporary sibling file and atomically renames onto `final_path`.
/// Safe against concurrent mmap readers (no SIGBUS). Returns 0 on success, negative errno on failure.
int yuan_yfl4_write_atomic(const char *final_path, const uint8_t *data, size_t size);

#ifdef __cplusplus
}
#endif

#endif /* YUANFTP_CSHIM_H */
