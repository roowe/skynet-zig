#include "skynet.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
