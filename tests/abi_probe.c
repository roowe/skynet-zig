#include "skynet.h"
#include "skynet_socket.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int
idle_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    (void)instance;
    (void)parameter;
    return skynet_socket_listen(context, "127.0.0.1", 0, 1) < 0;
}

void
idle_probe_release(void *instance) {
    (void)instance;
    puts("idle child released");
}

int
named_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    (void)instance;
    uint32_t parent = skynet_queryname(context, ".parent");
    const char *registered = skynet_command(context, "REG", ".native");
    if (registered == NULL || strcmp(registered, "native") != 0 || parent == 0 ||
        skynet_queryname(context, ":ff000001") != parent ||
        skynet_queryname(context, ".native") == 0)
        abort();
    return strcmp(parameter, "run") != 0;
}

struct probe {
    uint32_t handle;
    int calls;
    int fail_init;
    void *transferred;
    void *retained;
};

static void
check(int condition) {
    if (!condition) {
        fputs("C plugin ABI check failed\n", stderr);
        abort();
    }
}

static int
receive(struct skynet_context *context, void *userdata, int type, int session,
        uint32_t source, const void *data, size_t size) {
    struct probe *probe = userdata;
    check(source == probe->handle && skynet_current_handle() == probe->handle);
    check(type == PTYPE_TEXT && size == 4 && data != NULL);

    ++probe->calls;
    if (probe->calls == 1) {
        check(session == 1 && memcmp(data, "copy", 5) == 0);
        puts("copy");
        return 0;
    }

    check(probe->calls == 2 && session == 7);
    check(data == probe->transferred && memcmp(data, "keep", 4) == 0);
    probe->retained = (void *)data;
    skynet_command(context, "EXIT", NULL);
    char *rejected = skynet_malloc(1);
    check(rejected != NULL);
    check(skynet_send(context, 0, probe->handle, PTYPE_TEXT | PTYPE_TAG_DONTCOPY,
                      0, rejected, 1) == -1);
    puts("retain");
    return 1;
}

void *
abi_probe_create(void) {
    puts("create");
    return skynet_calloc(1, sizeof(struct probe));
}

int
abi_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    struct probe *probe = instance;
    check(skynet_current_handle() == UINT32_MAX);
    const char *handle = skynet_command(context, "REG", NULL);
    check(handle != NULL && handle[0] == ':');
    probe->handle = (uint32_t)strtoul(handle + 1, NULL, 16);
    check(probe->handle != 0);
    check(parameter != NULL);
    probe->fail_init = strcmp(parameter, "fail") == 0;
    check(probe->fail_init || strcmp(parameter, "deliver") == 0);
    skynet_callback(context, probe, receive);
    puts("init");

    char copied[] = "copy";
    check(skynet_send(context, 0, probe->handle, PTYPE_TEXT | PTYPE_TAG_ALLOCSESSION,
                      0, copied, 4) == 1);
    copied[0] = 'X';

    char *transferred = skynet_malloc(4);
    check(transferred != NULL);
    memcpy(transferred, "keep", 4);
    probe->transferred = transferred;
    check(skynet_send(NULL, probe->handle, probe->handle, PTYPE_TEXT | PTYPE_TAG_DONTCOPY,
                      7, transferred, 4) == 7);

    char *discarded = skynet_malloc(1);
    check(discarded != NULL);
    check(skynet_send(context, 0, probe->handle, PTYPE_TEXT | PTYPE_TAG_DONTCOPY,
                      8, discarded, 1) == 8);
    return probe->fail_init;
}

void
abi_probe_release(void *instance) {
    struct probe *probe = instance;
    if (probe->fail_init) {
        check(probe->calls == 0);
    } else {
        check(probe->calls == 2 && probe->retained != NULL);
        check(memcmp(probe->retained, "keep", 4) == 0);
        skynet_free(probe->retained);
    }
    skynet_free(probe);
    puts("release");
}

int
bare_init(void *instance, struct skynet_context *context, const char *parameter) {
    check(instance != NULL && parameter == NULL);
    skynet_command(context, "EXIT", NULL);
    puts("bare init");
    return 0;
}

void *
no_instance_create(void) {
    return NULL;
}

int
no_instance_init(void *instance, struct skynet_context *context, const char *parameter) {
    (void)instance;
    (void)context;
    (void)parameter;
    abort();
}

struct timer_probe {
    uint64_t earliest;
    int calls;
};

static int
receive_timeout(struct skynet_context *context, void *userdata, int type, int session,
                uint32_t source, const void *data, size_t size) {
    struct timer_probe *probe = userdata;
    check(type == PTYPE_RESPONSE && source == 0 && data == NULL && size == 0);
    ++probe->calls;
    if (probe->calls == 1) {
        check(session == 2);
        probe->earliest = skynet_now() + 2;
        const char *next = skynet_command(context, "TIMEOUT", "2");
        check(next != NULL && strcmp(next, "3") == 0);
        next = skynet_command(context, "TIMEOUT", "100");
        check(next != NULL && strcmp(next, "4") == 0);
        puts("immediate");
    } else {
        check(probe->calls == 2 && session == 3);
        check(skynet_now() >= probe->earliest);
        puts("timer");
        skynet_command(context, "EXIT", NULL);
    }
    return 0;
}

void *
timer_probe_create(void) {
    return skynet_calloc(1, sizeof(struct timer_probe));
}

int
timer_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    struct timer_probe *probe = instance;
    check(parameter == NULL);
    skynet_callback(context, probe, receive_timeout);
    check(skynet_send(context, 0, 0, PTYPE_TEXT | PTYPE_TAG_ALLOCSESSION, 0, NULL, 0) == 1);
    const char *session = skynet_command(context, "TIMEOUT", "0");
    check(session != NULL && strcmp(session, "2") == 0);
    return 0;
}

void
timer_probe_release(void *instance) {
    struct timer_probe *probe = instance;
    check(probe->calls == 2);
    skynet_free(probe);
    puts("timer release");
}

static const char socket_request[] = "loopback request";
static const char socket_reply[] = "reply";

struct socket_probe {
    int listener;
    int client;
    int peer;
    int opened;
    int closed;
    size_t request_bytes;
    size_t reply_bytes;
};

static int
receive_socket(struct skynet_context *context, void *userdata, int type, int session,
               uint32_t source, const void *data, size_t size) {
    struct socket_probe *probe = userdata;
    const struct skynet_socket_message *message = data;
    check(type == PTYPE_SOCKET && session == 0 && source == 0);
    check(message != NULL && size >= sizeof(*message));

    switch (message->type) {
    case SKYNET_SOCKET_TYPE_CONNECT:
        check(message->buffer == NULL);
        ++probe->opened;
        if (message->id == probe->listener) {
            char address[129];
            const size_t length = size - sizeof(*message);
            check(length > 0 && length < sizeof(address));
            memcpy(address, message + 1, length);
            address[length] = '\0';
            char *port = strrchr(address, ':');
            check(port != NULL);
            *port++ = '\0';
            check(strcmp(address, "127.0.0.1") == 0);
            probe->client = skynet_socket_connect(context, address, (int)strtol(port, NULL, 10));
            check(probe->client > 0);
        } else if (message->id == probe->client) {
            char *request = skynet_malloc(sizeof(socket_request) - 1);
            check(request != NULL);
            memcpy(request, socket_request, sizeof(socket_request) - 1);
            check(skynet_socket_send(context, probe->client, request, sizeof(socket_request) - 1) == 0);
        } else {
            check(message->id == probe->peer);
        }
        break;
    case SKYNET_SOCKET_TYPE_ACCEPT:
        check(message->id == probe->listener && message->ud > 0 && message->buffer == NULL);
        check(probe->peer == 0 && size > sizeof(*message));
        probe->peer = message->ud;
        skynet_socket_start(context, probe->peer);
        break;
    case SKYNET_SOCKET_TYPE_DATA: {
        check(message->ud > 0 && message->buffer != NULL && size == sizeof(*message));
        const size_t bytes = (size_t)message->ud;
        if (message->id == probe->peer) {
            check(probe->request_bytes + bytes < sizeof(socket_request));
            check(memcmp(message->buffer, socket_request + probe->request_bytes, bytes) == 0);
            probe->request_bytes += bytes;
            if (probe->request_bytes == sizeof(socket_request) - 1) {
                struct socket_sendbuffer reply = {
                    .id = probe->peer, .type = SOCKET_BUFFER_RAWPOINTER,
                    .buffer = socket_reply, .sz = sizeof(socket_reply) - 1,
                };
                check(skynet_socket_sendbuffer(context, &reply) == 0);
                skynet_socket_close(context, probe->peer);
            }
        } else {
            check(message->id == probe->client && probe->reply_bytes + bytes < sizeof(socket_reply));
            check(memcmp(message->buffer, socket_reply + probe->reply_bytes, bytes) == 0);
            probe->reply_bytes += bytes;
        }
        skynet_free(message->buffer);
        break;
    }
    case SKYNET_SOCKET_TYPE_CLOSE:
        check(message->buffer == NULL);
        ++probe->closed;
        if (message->id == probe->listener) {
            check(probe->closed == 3);
            check(skynet_socket_listen(context, "127.0.0.1", 0, 8) > 0);
            skynet_command(context, "EXIT", NULL);
            check(skynet_socket_listen(context, "127.0.0.1", 0, 8) == -1);
            puts("socket events delivered");
        } else {
            check(message->id == probe->client || message->id == probe->peer);
            if (probe->closed == 2) skynet_socket_shutdown(context, probe->listener);
        }
        break;
    default:
        check(0);
    }
    return 0;
}

void *
socket_probe_create(void) {
    return skynet_calloc(1, sizeof(struct socket_probe));
}

int
socket_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    struct socket_probe *probe = instance;
    check(parameter == NULL);
    skynet_callback(context, probe, receive_socket);
    probe->listener = skynet_socket_listen(context, "127.0.0.1", 0, 8);
    check(probe->listener > 0);
    skynet_socket_start(context, probe->listener);
    return 0;
}

void
socket_probe_release(void *instance) {
    struct socket_probe *probe = instance;
    check(probe->opened == 3 && probe->closed == 3);
    check(probe->request_bytes == sizeof(socket_request) - 1);
    check(probe->reply_bytes == sizeof(socket_reply) - 1);
    skynet_free(probe);
    puts("socket release");
}

static void
expect_setting(struct skynet_context *context, const char *key, const char *expected) {
    const char *value = skynet_command(context, "GETENV", key);
    check(value != NULL && strcmp(value, expected) == 0);
}

static int
receive_config(struct skynet_context *context, void *userdata, int type, int session,
               uint32_t source, const void *data, size_t size) {
    (void)userdata;
    check(type == PTYPE_TEXT && session == 0 && source == UINT32_C(0x07000001));
    check(data == NULL && size == 0);
    check(skynet_command(context, "GETENV", "runtime_value") == NULL);
    skynet_command(context, "SETENV", "runtime_value value with spaces");
    expect_setting(context, "runtime_value", "value with spaces");
    skynet_command(context, "SETENV", "runtime_value different");
    expect_setting(context, "runtime_value", "value with spaces");
    skynet_command(context, "EXIT", NULL);
    puts("config dispatched");
    return 0;
}

int
config_probe_init(void *instance, struct skynet_context *context, const char *parameter) {
    (void)instance;
    check(parameter != NULL && strcmp(parameter, "word two") == 0);
    expect_setting(context, "launch_argument", "word two");
    expect_setting(context, "config_flag", "false");
    expect_setting(context, "thread", "2.0");
    expect_setting(context, "harbor", "7.0");
    expect_setting(context, "logservice", "logger");
    expect_setting(context, "check_path", "./lualib/?.lua;./lualib/?/init.lua");
    const char *handle = skynet_command(context, "REG", NULL);
    check(handle != NULL && strcmp(handle, ":7000001") == 0);
    skynet_callback(context, NULL, receive_config);
    check(skynet_send(context, 0, UINT32_C(0x07000001), PTYPE_TEXT, 0, NULL, 0) == 0);
    puts("config launched");
    return 0;
}
