// Pure C macOS XPC MachServices bridge for KapiDesk headless daemons.
// Links ONLY libSystem.B.dylib (<xpc/xpc.h>, <dispatch/dispatch.h>).
// Zero AppKit, Cocoa, Foundation, or Flutter dependencies.

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include <xpc/xpc.h>

#define KAPI_XPC_MAX_RPC_BYTES (1024 * 1024)
#define KAPI_XPC_MAX_TIMEOUT_MS 60000ULL
#define KAPI_XPC_MAX_CONCURRENT_RPCS 16

typedef int (*kapi_xpc_open_ipc_cb)(
    void *ctx,
    uint32_t peer_euid,
    int32_t peer_pid,
    int *out_client_fd);

// rpc_cb returns 0 on success and populates *out_reply_json (malloc'd UTF-8
// string, freed by C via free()) and optionally *out_fd (>= 0 to transfer an
// owned fd over XPC, which C closes after attaching to the reply dictionary).
typedef int (*kapi_xpc_rpc_cb)(
    void *ctx,
    uint32_t peer_euid,
    int32_t peer_pid,
    const char *req_json,
    char **out_reply_json,
    int *out_fd);

typedef void (*kapi_xpc_drop_ctx_cb)(void *ctx);

typedef struct kapi_xpc_server_state {
    _Atomic int refcount;
    _Atomic int stopped;
    xpc_connection_t listener;
    dispatch_queue_t queue;
    dispatch_semaphore_t rpc_sem;
    kapi_xpc_open_ipc_cb open_ipc_cb;
    kapi_xpc_rpc_cb rpc_cb;
    kapi_xpc_drop_ctx_cb drop_ctx_cb;
    void *ctx;
} kapi_xpc_server_state_t;

static void kapi_xpc_state_retain(kapi_xpc_server_state_t *st) {
    atomic_fetch_add_explicit(&st->refcount, 1, memory_order_relaxed);
}

static void kapi_xpc_state_release(kapi_xpc_server_state_t *st) {
    if (atomic_fetch_sub_explicit(&st->refcount, 1, memory_order_acq_rel) == 1) {
        if (st->listener != NULL) {
            xpc_release(st->listener);
            st->listener = NULL;
        }
        if (st->queue != NULL) {
            dispatch_release(st->queue);
            st->queue = NULL;
        }
        if (st->rpc_sem != NULL) {
            dispatch_release(st->rpc_sem);
            st->rpc_sem = NULL;
        }
        if (st->drop_ctx_cb != NULL && st->ctx != NULL) {
            st->drop_ctx_cb(st->ctx);
            st->ctx = NULL;
        }
        free(st);
    }
}

static void kapi_xpc_set_fd_flags(int fd) {
    if (fd < 0) {
        return;
    }
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
    int status = fcntl(fd, F_GETFL);
    if (status >= 0) {
        (void)fcntl(fd, F_SETFL, status | O_NONBLOCK);
    }
}

static uint64_t kapi_xpc_clamp_timeout_ns(uint64_t timeout_ms) {
    uint64_t clamped = timeout_ms == 0 ? 1500ULL : timeout_ms;
    if (clamped > KAPI_XPC_MAX_TIMEOUT_MS) {
        clamped = KAPI_XPC_MAX_TIMEOUT_MS;
    }
    return clamped * NSEC_PER_MSEC;
}

static void kapi_xpc_handle_peer_event(
    kapi_xpc_server_state_t *st,
    xpc_connection_t peer,
    xpc_object_t event) {
    if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) {
        return;
    }
    if (atomic_load_explicit(&st->stopped, memory_order_acquire) != 0) {
        return;
    }

    const char *op = xpc_dictionary_get_string(event, "op");
    if (op == NULL) {
        xpc_object_t reply = xpc_dictionary_create_reply(event);
        if (reply != NULL) {
            xpc_dictionary_set_bool(reply, "ok", false);
            xpc_dictionary_set_string(reply, "error", "missing op");
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        }
        return;
    }

    uint32_t peer_euid = (uint32_t)xpc_connection_get_euid(peer);
    int32_t peer_pid = (int32_t)xpc_connection_get_pid(peer);

    if (strcmp(op, "open_ipc") == 0) {
        int client_fd = -1;
        int rc = -1;
        if (st->open_ipc_cb != NULL) {
            rc = st->open_ipc_cb(st->ctx, peer_euid, peer_pid, &client_fd);
        }
        xpc_object_t reply = xpc_dictionary_create_reply(event);
        if (reply != NULL) {
            if (rc == 0 && client_fd >= 0) {
                xpc_dictionary_set_bool(reply, "ok", true);
                xpc_dictionary_set_fd(reply, "fd", client_fd);
            } else {
                xpc_dictionary_set_bool(reply, "ok", false);
                xpc_dictionary_set_string(reply, "error", "open_ipc rejected");
            }
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        }
        if (client_fd >= 0) {
            close(client_fd);
        }
        return;
    }

    if (strcmp(op, "rpc") == 0) {
        const char *payload = xpc_dictionary_get_string(event, "payload");
        if (payload == NULL || strnlen(payload, KAPI_XPC_MAX_RPC_BYTES + 1) > KAPI_XPC_MAX_RPC_BYTES) {
            xpc_object_t reply = xpc_dictionary_create_reply(event);
            if (reply != NULL) {
                xpc_dictionary_set_bool(reply, "ok", false);
                xpc_dictionary_set_string(reply, "error", "invalid payload");
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
            return;
        }
        // Bound concurrent RPC worker threads so blocking RPCs can never exhaust
        // macOS libdispatch's global thread pool.
        if (dispatch_semaphore_wait(st->rpc_sem, DISPATCH_TIME_NOW) != 0) {
            xpc_object_t reply = xpc_dictionary_create_reply(event);
            if (reply != NULL) {
                xpc_dictionary_set_bool(reply, "ok", false);
                xpc_dictionary_set_string(reply, "error", "rpc concurrency limit reached");
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
            return;
        }
        char *payload_copy = strdup(payload);
        if (payload_copy == NULL) {
            dispatch_semaphore_signal(st->rpc_sem);
            return;
        }
        kapi_xpc_state_retain(st);
        xpc_retain(peer);
        xpc_retain(event);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (atomic_load_explicit(&st->stopped, memory_order_acquire) == 0 &&
                st->rpc_cb != NULL) {
                char *reply_json = NULL;
                int reply_fd = -1;
                int rc = st->rpc_cb(
                    st->ctx, peer_euid, peer_pid, payload_copy, &reply_json, &reply_fd);
                xpc_object_t reply = xpc_dictionary_create_reply(event);
                if (reply != NULL) {
                    if (rc == 0 && reply_json != NULL) {
                        xpc_dictionary_set_bool(reply, "ok", true);
                        xpc_dictionary_set_string(reply, "payload", reply_json);
                        if (reply_fd >= 0) {
                            xpc_dictionary_set_fd(reply, "fd", reply_fd);
                        }
                    } else {
                        xpc_dictionary_set_bool(reply, "ok", false);
                        xpc_dictionary_set_string(
                            reply,
                            "error",
                            reply_json != NULL ? reply_json : "rpc failed");
                    }
                    xpc_connection_send_message(peer, reply);
                    xpc_release(reply);
                }
                if (reply_fd >= 0) {
                    close(reply_fd);
                }
                if (reply_json != NULL) {
                    free(reply_json);
                }
            }
            free(payload_copy);
            xpc_release(event);
            xpc_release(peer);
            dispatch_semaphore_signal(st->rpc_sem);
            kapi_xpc_state_release(st);
        });
        return;
    }

    xpc_object_t reply = xpc_dictionary_create_reply(event);
    if (reply != NULL) {
        xpc_dictionary_set_bool(reply, "ok", false);
        xpc_dictionary_set_string(reply, "error", "unknown op");
        xpc_connection_send_message(peer, reply);
        xpc_release(reply);
    }
}

void *kapi_xpc_server_start(
    const char *service_name,
    int is_anonymous,
    kapi_xpc_open_ipc_cb open_ipc_cb,
    kapi_xpc_rpc_cb rpc_cb,
    kapi_xpc_drop_ctx_cb drop_ctx_cb,
    void *ctx) {
    kapi_xpc_server_state_t *st =
        (kapi_xpc_server_state_t *)calloc(1, sizeof(kapi_xpc_server_state_t));
    if (st == NULL) {
        return NULL;
    }
    atomic_init(&st->refcount, 2); // 1 for caller handle + 1 for listener cancel handler
    atomic_init(&st->stopped, 0);
    st->open_ipc_cb = open_ipc_cb;
    st->rpc_cb = rpc_cb;
    st->drop_ctx_cb = drop_ctx_cb;
    st->ctx = ctx;
    st->queue = dispatch_queue_create("work.kapi.kapidesk.xpc.server", DISPATCH_QUEUE_SERIAL);
    st->rpc_sem = dispatch_semaphore_create(KAPI_XPC_MAX_CONCURRENT_RPCS);
    if (st->queue == NULL || st->rpc_sem == NULL) {
        if (st->queue != NULL) dispatch_release(st->queue);
        if (st->rpc_sem != NULL) dispatch_release(st->rpc_sem);
        free(st);
        return NULL;
    }

    if (is_anonymous != 0) {
        st->listener = xpc_connection_create(NULL, st->queue);
    } else if (service_name != NULL && service_name[0] != '\0') {
        st->listener = xpc_connection_create_mach_service(
            service_name,
            st->queue,
            XPC_CONNECTION_MACH_SERVICE_LISTENER);
    }

    if (st->listener == NULL) {
        dispatch_release(st->rpc_sem);
        dispatch_release(st->queue);
        free(st);
        return NULL;
    }

    xpc_connection_set_event_handler(st->listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) == XPC_TYPE_ERROR) {
            if (peer == XPC_ERROR_CONNECTION_INVALID) {
                atomic_store_explicit(&st->stopped, 1, memory_order_release);
                kapi_xpc_state_release(st);
            }
            return;
        }
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) {
            return;
        }
        if (atomic_load_explicit(&st->stopped, memory_order_acquire) != 0) {
            xpc_connection_cancel(peer);
            return;
        }
        kapi_xpc_state_retain(st);
        xpc_connection_set_target_queue(peer, st->queue);
        xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_ERROR) {
                if (event == XPC_ERROR_CONNECTION_INVALID) {
                    kapi_xpc_state_release(st);
                }
                return;
            }
            kapi_xpc_handle_peer_event(st, peer, event);
        });
        xpc_connection_resume(peer);
    });

    xpc_connection_resume(st->listener);
    return (void *)st;
}

void *kapi_xpc_server_copy_endpoint(void *server_handle) {
    if (server_handle == NULL) {
        return NULL;
    }
    kapi_xpc_server_state_t *st = (kapi_xpc_server_state_t *)server_handle;
    if (st->listener == NULL) {
        return NULL;
    }
    return (void *)xpc_endpoint_create(st->listener);
}

int kapi_xpc_server_is_alive(void *server_handle) {
    if (server_handle == NULL) {
        return 0;
    }
    kapi_xpc_server_state_t *st = (kapi_xpc_server_state_t *)server_handle;
    if (st->listener == NULL) {
        return 0;
    }
    return atomic_load_explicit(&st->stopped, memory_order_acquire) == 0 ? 1 : 0;
}

void kapi_xpc_endpoint_release(void *endpoint) {
    if (endpoint != NULL) {
        xpc_release((xpc_object_t)endpoint);
    }
}

void kapi_xpc_server_stop(void *server_handle) {
    if (server_handle == NULL) {
        return;
    }
    kapi_xpc_server_state_t *st = (kapi_xpc_server_state_t *)server_handle;
    atomic_store_explicit(&st->stopped, 1, memory_order_release);
    if (st->listener != NULL) {
        xpc_connection_cancel(st->listener);
    }
    kapi_xpc_state_release(st);
}

static xpc_connection_t kapi_xpc_create_client_conn(
    const char *service_name,
    void *endpoint,
    int privileged,
    dispatch_queue_t q) {
    if (endpoint != NULL) {
        return xpc_connection_create_from_endpoint((xpc_endpoint_t)endpoint);
    }
    if (service_name == NULL || service_name[0] == '\0') {
        return NULL;
    }
    uint64_t flags = privileged != 0 ? XPC_CONNECTION_MACH_SERVICE_PRIVILEGED : 0;
    return xpc_connection_create_mach_service(service_name, q, flags);
}

static bool kapi_xpc_verify_server_euid(
    xpc_connection_t conn,
    int require_root_server,
    int is_anonymous_endpoint) {
    if (is_anonymous_endpoint != 0) {
        return true;
    }
    uid_t server_euid = xpc_connection_get_euid(conn);
    if (require_root_server != 0) {
        return server_euid == 0;
    }
    uid_t self_euid = geteuid();
    return server_euid == self_euid || server_euid == 0;
}

int kapi_xpc_client_open_ipc(
    const char *service_name,
    void *endpoint,
    int privileged,
    int require_root_server,
    uint64_t timeout_ms,
    int *out_fd) {
    if (out_fd == NULL) {
        return EINVAL;
    }
    *out_fd = -1;

    dispatch_queue_t q =
        dispatch_queue_create("work.kapi.kapidesk.xpc.client.ipc", DISPATCH_QUEUE_SERIAL);
    if (q == NULL) {
        return ENOMEM;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    if (sem == NULL) {
        dispatch_release(q);
        return ENOMEM;
    }
    xpc_connection_t conn = kapi_xpc_create_client_conn(service_name, endpoint, privileged, q);
    if (conn == NULL) {
        dispatch_release(sem);
        dispatch_release(q);
        return ENOENT;
    }
    if (endpoint != NULL) {
        xpc_connection_set_target_queue(conn, q);
    }
    xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
        (void)event;
    });
    xpc_connection_resume(conn);

    xpc_object_t req = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(req, "op", "open_ipc");

    __block int result_code = EIO;
    __block int result_fd = -1;
    __block bool timed_out = false;
    int is_anon = endpoint != NULL ? 1 : 0;

    xpc_connection_send_message_with_reply(conn, req, q, ^(xpc_object_t reply) {
        if (timed_out) {
            return;
        }
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
            result_code = ECONNREFUSED;
            dispatch_semaphore_signal(sem);
            return;
        }
        if (!kapi_xpc_verify_server_euid(conn, require_root_server, is_anon)) {
            result_code = EACCES;
            dispatch_semaphore_signal(sem);
            return;
        }
        if (!xpc_dictionary_get_bool(reply, "ok")) {
            result_code = EACCES;
            dispatch_semaphore_signal(sem);
            return;
        }
        int fd = xpc_dictionary_dup_fd(reply, "fd");
        if (fd < 0) {
            result_code = EBADF;
            dispatch_semaphore_signal(sem);
            return;
        }
        kapi_xpc_set_fd_flags(fd);
        result_fd = fd;
        result_code = 0;
        dispatch_semaphore_signal(sem);
    });
    xpc_release(req);

    uint64_t wait_ns = kapi_xpc_clamp_timeout_ns(timeout_ms);
    long wait_rc = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_ns));
    if (wait_rc != 0) {
        xpc_connection_cancel(conn);
        dispatch_sync(q, ^{
            timed_out = true;
            if (result_fd >= 0) {
                close(result_fd);
                result_fd = -1;
            }
            result_code = ETIMEDOUT;
        });
    } else {
        xpc_connection_cancel(conn);
        dispatch_sync(q, ^{});
    }

    xpc_release(conn);
    dispatch_release(sem);
    dispatch_release(q);

    if (result_code == 0 && result_fd >= 0) {
        *out_fd = result_fd;
        return 0;
    }
    if (result_fd >= 0) {
        close(result_fd);
    }
    return result_code;
}

int kapi_xpc_client_rpc(
    const char *service_name,
    void *endpoint,
    int privileged,
    int require_root_server,
    const char *req_json,
    uint64_t timeout_ms,
    char **out_reply_json,
    int *out_fd) {
    if (req_json == NULL || out_reply_json == NULL) {
        return EINVAL;
    }
    *out_reply_json = NULL;
    if (out_fd != NULL) {
        *out_fd = -1;
    }

    dispatch_queue_t q =
        dispatch_queue_create("work.kapi.kapidesk.xpc.client.rpc", DISPATCH_QUEUE_SERIAL);
    if (q == NULL) {
        return ENOMEM;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    if (sem == NULL) {
        dispatch_release(q);
        return ENOMEM;
    }
    xpc_connection_t conn = kapi_xpc_create_client_conn(service_name, endpoint, privileged, q);
    if (conn == NULL) {
        dispatch_release(sem);
        dispatch_release(q);
        return ENOENT;
    }
    if (endpoint != NULL) {
        xpc_connection_set_target_queue(conn, q);
    }
    xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
        (void)event;
    });
    xpc_connection_resume(conn);

    xpc_object_t req = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(req, "op", "rpc");
    xpc_dictionary_set_string(req, "payload", req_json);

    __block int result_code = EIO;
    __block char *result_json = NULL;
    __block int result_fd = -1;
    __block bool timed_out = false;
    int is_anon = endpoint != NULL ? 1 : 0;
    bool want_fd = out_fd != NULL;

    xpc_connection_send_message_with_reply(conn, req, q, ^(xpc_object_t reply) {
        if (timed_out) {
            return;
        }
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
            result_code = ECONNREFUSED;
            dispatch_semaphore_signal(sem);
            return;
        }
        if (!kapi_xpc_verify_server_euid(conn, require_root_server, is_anon)) {
            result_code = EACCES;
            dispatch_semaphore_signal(sem);
            return;
        }
        if (!xpc_dictionary_get_bool(reply, "ok")) {
            const char *err = xpc_dictionary_get_string(reply, "error");
            if (err != NULL) {
                result_json = strdup(err);
            }
            result_code = EACCES;
            dispatch_semaphore_signal(sem);
            return;
        }
        const char *payload = xpc_dictionary_get_string(reply, "payload");
        if (payload == NULL) {
            result_code = EPROTO;
            dispatch_semaphore_signal(sem);
            return;
        }
        result_json = strdup(payload);
        if (result_json == NULL) {
            result_code = ENOMEM;
            dispatch_semaphore_signal(sem);
            return;
        }
        if (want_fd) {
            int fd = xpc_dictionary_dup_fd(reply, "fd");
            if (fd >= 0) {
                kapi_xpc_set_fd_flags(fd);
                result_fd = fd;
            }
        }
        result_code = 0;
        dispatch_semaphore_signal(sem);
    });
    xpc_release(req);

    uint64_t wait_ns = kapi_xpc_clamp_timeout_ns(timeout_ms);
    long wait_rc = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_ns));
    if (wait_rc != 0) {
        xpc_connection_cancel(conn);
        dispatch_sync(q, ^{
            timed_out = true;
            if (result_json != NULL) {
                free(result_json);
                result_json = NULL;
            }
            if (result_fd >= 0) {
                close(result_fd);
                result_fd = -1;
            }
            result_code = ETIMEDOUT;
        });
    } else {
        xpc_connection_cancel(conn);
        dispatch_sync(q, ^{});
    }

    xpc_release(conn);
    dispatch_release(sem);
    dispatch_release(q);

    *out_reply_json = result_json;
    if (out_fd != NULL) {
        *out_fd = result_fd;
    } else if (result_fd >= 0) {
        close(result_fd);
    }
    return result_code;
}

void kapi_xpc_free_string(char *s) {
    if (s != NULL) {
        free(s);
    }
}

char *kapi_xpc_alloc_string(const char *s, size_t len) {
    char *buf = (char *)malloc(len + 1);
    if (buf == NULL) {
        return NULL;
    }
    if (len > 0 && s != NULL) {
        memcpy(buf, s, len);
    }
    buf[len] = '\0';
    return buf;
}

int kapi_xpc_create_socketpair(int *out_server_fd, int *out_client_fd) {
    if (out_server_fd == NULL || out_client_fd == NULL) {
        return EINVAL;
    }
    int fds[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
        return errno;
    }
    kapi_xpc_set_fd_flags(fds[0]);
    kapi_xpc_set_fd_flags(fds[1]);
    *out_server_fd = fds[0];
    *out_client_fd = fds[1];
    return 0;
}
