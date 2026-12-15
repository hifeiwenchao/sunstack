#include "CEmulatorPreview.h"
#include <curl/curl.h>
#include <stdbool.h>
#include <string.h>

struct Response {
    unsigned char *bytes;
    size_t capacity;
    size_t length;
    bool success;
};

static size_t receive_pixels(char *data, size_t size, size_t count, void *context) {
    struct Response *response = context;
    size_t length = size * count;
    if (length > response->capacity - response->length) return 0;
    memcpy(response->bytes + response->length, data, length);
    response->length += length;
    return length;
}

static size_t receive_header(char *data, size_t size, size_t count, void *context) {
    struct Response *response = context;
    size_t length = size * count;
    const char status[] = "grpc-status: 0\r\n";
    if (length == sizeof(status) - 1 && memcmp(data, status, length) == 0) response->success = true;
    return length;
}

size_t sunstack_capture(int port, const char *token, void *buffer, size_t capacity) {
    // One uncompressed gRPC ImageFormat request for native-size RGBA8888.
    static const unsigned char request[] = {0, 0, 0, 0, 2, 8, 1};
    struct Response response = {buffer, capacity, 0, false};
    CURL *curl = curl_easy_init();
    if (!curl) return 0;
    struct curl_slist *headers = curl_slist_append(NULL, "content-type: application/grpc");
    if (!headers || !curl_slist_append(headers, "te: trailers")) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_URL, "http://127.0.0.1/android.emulation.control.EmulatorController/getScreenshot") != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_PORT, (long)port) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_PROXY, "") != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_HTTPAUTH, CURLAUTH_BEARER) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_XOAUTH2_BEARER, token) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)sizeof(request)) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_POSTFIELDS, request) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 300L) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_FAILONERROR, 1L) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, receive_pixels) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_WRITEDATA, &response) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, receive_header) != CURLE_OK) goto cleanup;
    if (curl_easy_setopt(curl, CURLOPT_HEADERDATA, &response) != CURLE_OK) goto cleanup;
    if (curl_easy_perform(curl) != CURLE_OK) response.success = false;

cleanup:
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    return response.success ? response.length : 0;
}
