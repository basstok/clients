#ifndef BASSTOK_PHONE_ENDPOINT_H
#define BASSTOK_PHONE_ENDPOINT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct phone_endpoint;

enum phone_endpoint_state {
    PHONE_ENDPOINT_CONNECTING,
    PHONE_ENDPOINT_REGISTERED,
    PHONE_ENDPOINT_RINGING,
    PHONE_ENDPOINT_ANSWERING,
    PHONE_ENDPOINT_LIVE,
    PHONE_ENDPOINT_ENDED
};

enum phone_endpoint_reason {
    PHONE_ENDPOINT_NONE,
    PHONE_ENDPOINT_OWNER,
    PHONE_ENDPOINT_REMOTE,
    PHONE_ENDPOINT_TIMEOUT,
    PHONE_ENDPOINT_TRANSPORT,
    PHONE_ENDPOINT_PROTOCOL,
    PHONE_ENDPOINT_AUTHENTICATION,
    PHONE_ENDPOINT_AUDIO,
    PHONE_ENDPOINT_MEDIA
};

enum phone_endpoint_audio {
    PHONE_ENDPOINT_PLATFORM_AUDIO,
    PHONE_ENDPOINT_TEST_INACTIVE_AUDIO
};

enum phone_endpoint_direction {
    PHONE_ENDPOINT_INCOMING = 0,
    PHONE_ENDPOINT_OUTGOING = 1
};

struct phone_endpoint_config {
    const char *call_id;
    const char *registrar_uri;
    const char *answer_token;
    const char *tls_certificate_pem;
    const char *resolved_peer_address;
    enum phone_endpoint_audio audio;
    enum phone_endpoint_direction direction;
    uint32_t setup_timeout_ms;
    /* An optional local duration limit. Zero uses the existing SIP lifetime. */
    uint32_t live_timeout_ms;
    bool initial_muted;
};

struct phone_endpoint_event {
    enum phone_endpoint_state state;
    enum phone_endpoint_reason reason;
    int error;
    bool muted;
    bool keypad_available;
    bool media_starting;
    bool held;
    bool hold_pending;
};

typedef void (phone_endpoint_event_h)(
    const struct phone_endpoint_event *borrowed_event, void *borrowed_argument);

int phone_endpoint_create(struct phone_endpoint **owned_endpoint,
    const struct phone_endpoint_config *copied_config,
    phone_endpoint_event_h *worker_thread_handler, void *borrowed_argument);
int phone_endpoint_answer(struct phone_endpoint *endpoint);
int phone_endpoint_mute(struct phone_endpoint *endpoint, bool muted);
int phone_endpoint_hold(struct phone_endpoint *endpoint, bool held);
/* Pause or resume local audio devices on an established call. */
int phone_endpoint_set_audio_active(struct phone_endpoint *endpoint, bool active);
int phone_endpoint_digits(struct phone_endpoint *endpoint, const char *digits);
int phone_endpoint_hangup(struct phone_endpoint *endpoint);
int phone_endpoint_destroy(struct phone_endpoint **owned_endpoint);

#ifdef __cplusplus
}
#endif

#endif
