#define _GNU_SOURCE
#include "skynet.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

extern void skynet_log_error(const char *message, size_t len);

/* Zig's LLVM backend cannot define C variadic functions on Linux AArch64. */
void
skynet_error(struct skynet_context *context, const char *format, ...) {
    (void)context;
    va_list args;
    va_start(args, format);
    char *message;
    int length = vasprintf(&message, format, args);
    va_end(args);
    if (length >= 0) {
        skynet_log_error(message, (size_t)length);
        free(message);
    }
}
