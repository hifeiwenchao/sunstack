#pragma once
#include <stddef.h>

// Returns the number of bytes received, or zero if the request failed.
size_t sunstack_capture(int port, const char *token, void *buffer, size_t capacity);
