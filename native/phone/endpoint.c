#include <re.h>
#include <baresip.h>
#include <openssl/crypto.h>
#include <openssl/rand.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "endpoint.h"
#ifdef PHONE_ENDPOINT_TEST_AUDIO
#include "endpoint_test_audio.h"
#endif

enum { COMMAND_ANSWER = 1, COMMAND_MUTE = 2, COMMAND_HANGUP = 4, COMMAND_HOLD = 8,
       COMMAND_AUDIO_ACTIVE = 16 };

struct phone_endpoint {
    pthread_t thread;
    pthread_mutex_t mutex;
    struct mqueue *commands;
    unsigned pending;
    bool wake_pending;
    bool accepting;
    bool requested_mute;
    bool requested_hold;
    bool requested_audio_active;
    bool live_ready;
    bool hold_command_pending;
    uint64_t hold_deadline;
    bool keypad_ready;
    char digits[16];
    size_t digit_count;
    uint64_t digit_release;
    uint64_t digit_next;
    atomic_bool cancelled;
    struct phone_endpoint_event event;
    phone_endpoint_event_h *handler;
    void *argument;
    struct ua *agent;
    struct call *call;
    struct sip_lsnr *responses;
    struct sip_keepalive *keepalive;
    void *flow;
    struct tcp_conn *connection;
    struct sa peer;
    struct sa local;
    struct tmr timer;
    uint64_t setup_deadline;
    uint64_t phase_deadline;
    uint64_t traffic_window;
    unsigned messages;
    uint32_t setup_ms;
    uint32_t live_ms;
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    atomic_uint_fast64_t test_deadline_advance_ms;
#endif
    unsigned sequence;
    bool authorized;
    bool invited;
    bool cleaning;
    bool event_registered;
    enum phone_endpoint_audio audio;
    enum phone_endpoint_direction direction;
    char call_id[65];
    char token[65];
    char registrar[320];
    char hostname[254];
    char account[328];
    char destination[329];
    char tag[33];
    char branch[64];
    char *certificate;
};

static atomic_bool owned;
static _Thread_local struct phone_endpoint *current_endpoint;

#ifdef PHONE_ENDPOINT_TEST_AUDIO
void phone_endpoint_test_advance_deadline_clock(struct phone_endpoint *endpoint, uint64_t milliseconds)
{
    atomic_store(&endpoint->test_deadline_advance_ms, milliseconds);
}

bool phone_endpoint_test_deadline_clock_observed(const struct phone_endpoint *endpoint)
{
    return atomic_load(&endpoint->test_deadline_advance_ms) == 0;
}
#endif

static void emit(struct phone_endpoint *endpoint)
{
    endpoint->handler(&endpoint->event, endpoint->argument);
}

static void terminal(struct phone_endpoint *endpoint,
                     enum phone_endpoint_reason reason, int error)
{
    if (endpoint->event.state == PHONE_ENDPOINT_ENDED)
        return;
    endpoint->event.state = PHONE_ENDPOINT_ENDED;
    endpoint->event.reason = reason;
    endpoint->event.error = error;
    pthread_mutex_lock(&endpoint->mutex);
    endpoint->keypad_ready = false;
    endpoint->live_ready = false;
    endpoint->digit_count = 0;
    OPENSSL_cleanse(endpoint->digits, sizeof(endpoint->digits));
    pthread_mutex_unlock(&endpoint->mutex);
    endpoint->event.keypad_available = false;
    endpoint->phase_deadline = tmr_jiffies() + 5000;
    atomic_store(&endpoint->cancelled, true);
    OPENSSL_cleanse(endpoint->token, sizeof(endpoint->token));
    emit(endpoint);
}

static bool active(struct phone_endpoint *endpoint)
{
    if (atomic_load(&endpoint->cancelled))
        terminal(endpoint, PHONE_ENDPOINT_OWNER, 0);
    return endpoint->event.state != PHONE_ENDPOINT_ENDED;
}

static bool bounded_message(const struct sip_msg *message, size_t bytes)
{
    return message && message->mb && message->mb->end <= bytes &&
        list_count(&message->hdrl) <= 64 &&
        sip_msg_hdr_count(message, SIP_HDR_FROM) == 1 &&
        sip_msg_hdr_count(message, SIP_HDR_TO) == 1 &&
        sip_msg_hdr_count(message, SIP_HDR_CALL_ID) == 1 &&
        sip_msg_hdr_count(message, SIP_HDR_CSEQ) == 1 &&
        sip_msg_hdr_count(message, SIP_HDR_CONTENT_LENGTH) == 1 &&
        !sip_msg_hdr_count(message, SIP_HDR_ROUTE) &&
        !sip_msg_hdr_count(message, SIP_HDR_RECORD_ROUTE) &&
        !sip_msg_hdr_count(message, SIP_HDR_REQUIRE);
}

static void trace(bool sending, enum sip_transp transport,
                  const struct sa *source, const struct sa *destination,
                  const uint8_t *bytes, size_t size, void *argument)
{
    struct phone_endpoint *endpoint = current_endpoint;
    (void)destination;
    (void)argument;
    if (sending || !endpoint || endpoint->cleaning)
        return;
    uint64_t now = tmr_jiffies();
    if (now - endpoint->traffic_window >= 60000) {
        endpoint->traffic_window = now;
        endpoint->messages = 0;
    }
    struct mbuf *buffer = size <= 32768 ? mbuf_alloc(size) : NULL;
    struct sip_msg *message = NULL;
    int error = size > 32768 || transport != SIP_TRANSP_TLS ||
        !sa_cmp(source, &endpoint->peer, SA_ALL) || ++endpoint->messages > 128
        ? EPROTO : buffer ? mbuf_write_mem(buffer, bytes, size) : ENOMEM;
    if (!error) {
        buffer->pos = 0;
        error = sip_msg_decode(&message, buffer);
    }
    if (!error && (!bounded_message(message, 32768) ||
        mbuf_get_left(message->mb) > 16384))
        error = EBADMSG;
    if (!error && message->req &&
        (pl_strcmp(&message->met, "INVITE") && pl_strcmp(&message->met, "ACK") &&
         pl_strcmp(&message->met, "BYE") && pl_strcmp(&message->met, "CANCEL") &&
         pl_strcmp(&message->met, "OPTIONS")))
        error = ENOTSUP;
    if (!error && message->req && !pl_strcmp(&message->met, "INVITE") &&
        pl_isset(&message->to.tag))
        error = ENOTSUP;
    if (!error && !message->req && endpoint->direction == PHONE_ENDPOINT_OUTGOING &&
        !pl_strcmp(&message->cseq.met, "INVITE") &&
        message->scode >= 200 && message->scode < 300 &&
        (pl_strcasecmp(&message->ctyp.type, "application") ||
         pl_strcasecmp(&message->ctyp.subtype, "sdp") || !mbuf_get_left(message->mb)))
        error = EBADMSG;
    mem_deref(message);
    mem_deref(buffer);
    if (error) {
        terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, error);
        sip_pinned_close(uag_sip());
    }
}

static void flow_closed(int error, void *argument)
{
    struct phone_endpoint *endpoint = argument;
    if (!endpoint->cleaning)
        terminal(endpoint, PHONE_ENDPOINT_TRANSPORT, error);
}

static int encode_register(struct phone_endpoint *endpoint, struct mbuf *buffer,
                           const struct httpauth_digest_chall *challenge)
{
    mbuf_set_posend(buffer, 0, 0);
    re_snprintf(endpoint->branch, sizeof(endpoint->branch), "z9hG4bK%s%u",
                endpoint->tag, endpoint->sequence);
    int error = mbuf_printf(buffer,
        "REGISTER %s SIP/2.0\r\nVia: SIP/2.0/TLS %J;branch=%s;rport\r\n"
        "Max-Forwards: 70\r\nFrom: <%s>;tag=%s\r\nTo: <%s>\r\n"
        "Call-ID: native-%s\r\nCSeq: %u REGISTER\r\nContact: <%s>\r\n",
        endpoint->registrar, &endpoint->local, endpoint->branch, endpoint->account,
        endpoint->tag, endpoint->account, endpoint->tag, endpoint->sequence,
        endpoint->destination);
    if (!error && challenge) {
        uint8_t ha1[16], ha2[16], proof[16];
        error = md5_printf(ha1, "%s:%s:%s", endpoint->call_id,
                           endpoint->hostname, endpoint->token);
        if (!error)
            error = md5_printf(ha2, "REGISTER:%s", endpoint->registrar);
        if (!error)
            error = md5_printf(proof, "%w:%r:00000001:%s:auth:%w",
                               ha1, sizeof(ha1), &challenge->nonce, endpoint->tag,
                               ha2, sizeof(ha2));
        if (!error)
            error = mbuf_printf(buffer,
                "Authorization: Digest username=\"%s\", realm=\"%s\", "
                "nonce=\"%r\", uri=\"%s\", response=\"%w\", algorithm=MD5, "
                "qop=auth, nc=00000001, cnonce=\"%s\"\r\n",
                endpoint->call_id, endpoint->hostname, &challenge->nonce,
                endpoint->registrar, proof, sizeof(proof), endpoint->tag);
        OPENSSL_cleanse(ha1, sizeof(ha1));
        OPENSSL_cleanse(ha2, sizeof(ha2));
        OPENSSL_cleanse(proof, sizeof(proof));
    }
    if (!error)
        error = mbuf_write_str(buffer, "Content-Length: 0\r\n\r\n");
    buffer->pos = 0;
    return error;
}

static int connected(struct sa *source, const struct sa *destination,
                     struct mbuf *buffer, void *argument)
{
    struct phone_endpoint *endpoint = argument;
    if (!active(endpoint) || !sa_cmp(destination, &endpoint->peer, SA_ALL))
        return ECANCELED;
    endpoint->local = *source;
    return encode_register(endpoint, buffer, NULL);
}

static bool challenge_safe(const struct pl *value)
{
    if (!value->l || value->l > 256)
        return false;
    for (size_t offset = 0; offset < value->l; ++offset) {
        unsigned char byte = (unsigned char)value->p[offset];
        if (byte < 33 || byte > 126 || byte == '"' || byte == '\\')
            return false;
    }
    return true;
}

static void secret_buffer_destroy(void *argument)
{
    struct mbuf *buffer = argument;
    OPENSSL_cleanse(buffer->buf, buffer->size);
    mem_deref(buffer->buf);
}

static void dial(struct phone_endpoint *endpoint)
{
    if (!active(endpoint) || endpoint->direction != PHONE_ENDPOINT_OUTGOING ||
        endpoint->invited || endpoint->event.state != PHONE_ENDPOINT_REGISTERED)
        return;
    endpoint->invited = true;
    endpoint->authorized = true;
    endpoint->event.state = PHONE_ENDPOINT_ANSWERING;
    emit(endpoint);
    if (!active(endpoint))
        return;
    struct call *call = NULL;
    int error = ua_connect(endpoint->agent, &call, NULL, endpoint->destination, VIDMODE_OFF);
    if (error)
        terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, error);
    else
        endpoint->call = mem_ref(call);
}

static bool registration_response(const struct sip_msg *message, void *argument)
{
    struct phone_endpoint *endpoint = argument;
    if (pl_strcmp(&message->cseq.met, "REGISTER"))
        return false;
    if (!active(endpoint))
        return true;
    char identity[48];
    re_snprintf(identity, sizeof(identity), "native-%s", endpoint->tag);
    int error = !bounded_message(message, 8192) || mbuf_get_left(message->mb) ||
        message->tp != SIP_TRANSP_TLS || !sa_cmp(&message->src, &endpoint->peer, SA_ALL) ||
        (endpoint->flow && message->sock != endpoint->flow) ||
        pl_strcmp(&message->callid, identity) ||
        pl_strcmp(&message->via.branch, endpoint->branch) ||
        pl_strcmp(&message->from.auri, endpoint->account) ||
        pl_strcmp(&message->from.tag, endpoint->tag) ||
        pl_strcmp(&message->to.auri, endpoint->account) ||
        message->cseq.num != endpoint->sequence ? EPROTO : 0;
    if (!error && endpoint->sequence == 1 && message->scode == 401) {
        struct httpauth_digest_chall challenge;
        const struct sip_hdr *header = sip_msg_hdr(message, SIP_HDR_WWW_AUTHENTICATE);
        if (!header || sip_msg_hdr_count(message, SIP_HDR_WWW_AUTHENTICATE) != 1 ||
            sip_msg_hdr_count(message, SIP_HDR_PROXY_AUTHENTICATE) ||
            httpauth_digest_challenge_decode(&challenge, &header->val) ||
            pl_strcmp(&challenge.realm, endpoint->hostname) ||
            pl_strcasecmp(&challenge.algorithm, "MD5") ||
            pl_strcmp(&challenge.qop, "auth") || !challenge_safe(&challenge.nonce) ||
            pl_isset(&challenge.opaque))
            error = EAUTH;
        const struct sip_pinned_limits limits = {32768, 65536, 5000};
        if (!error)
            error = sip_pin_tls(uag_sip(), message, &limits, flow_closed, endpoint);
        if (!error) {
            endpoint->flow = mem_ref(message->sock);
            endpoint->connection = mem_ref(sip_msg_tcpconn(message));
            ++endpoint->sequence;
            struct mbuf *buffer = mbuf_alloc(8192);
            if (buffer)
                mem_destructor(buffer, secret_buffer_destroy);
            error = buffer ? encode_register(endpoint, buffer, &challenge) : ENOMEM;
            if (!error && active(endpoint))
                error = sip_send(uag_sip(), endpoint->flow, SIP_TRANSP_TLS,
                                 &endpoint->peer, buffer);
            mem_deref(buffer);
            OPENSSL_cleanse(endpoint->token, sizeof(endpoint->token));
        }
    }
    else if (!error && endpoint->sequence == 2 && message->scode == 200) {
        if (endpoint->event.state == PHONE_ENDPOINT_CONNECTING) {
            // Speech uses RTP. Even a busy conversation can leave the pinned
            // signaling flow idle for libre's entire 900-second TCP timeout.
            error = sip_keepalive_start(&endpoint->keepalive, uag_sip(), message,
                                        30, flow_closed, endpoint);
            if (error) {
                terminal(endpoint, PHONE_ENDPOINT_TRANSPORT, error);
                return true;
            }
            endpoint->event.state = PHONE_ENDPOINT_REGISTERED;
            endpoint->phase_deadline = endpoint->setup_deadline;
            emit(endpoint);
            dial(endpoint);
        }
    }
    else if (!error)
        error = EAUTH;
    if (error)
        terminal(endpoint, PHONE_ENDPOINT_AUTHENTICATION, error);
    return true;
}

static void answer(struct phone_endpoint *endpoint)
{
    if (!active(endpoint) || endpoint->direction != PHONE_ENDPOINT_INCOMING ||
        !endpoint->authorized || !endpoint->call ||
        endpoint->event.state != PHONE_ENDPOINT_RINGING)
        return;
    endpoint->event.state = PHONE_ENDPOINT_ANSWERING;
    audio_mute(call_audio(endpoint->call), endpoint->event.muted);
    emit(endpoint);
    if (!active(endpoint))
        return;
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    int media_error = phone_endpoint_test_audio_media(endpoint->call);
    if (media_error) {
        terminal(endpoint, PHONE_ENDPOINT_MEDIA, media_error);
        return;
    }
#endif
    int error = call_answer(endpoint->call, 200, VIDMODE_OFF);
    if (error)
        terminal(endpoint, PHONE_ENDPOINT_AUDIO, error);
}

static void native_event(enum bevent_ev event, struct bevent *data, void *argument)
{
    struct phone_endpoint *endpoint = argument;
    if (endpoint->cleaning)
        return;
    if (event == BEVENT_SIPSESS_CONN) {
        const struct sip_msg *message = bevent_get_msg(data);
        bevent_stop(data);
        if (!active(endpoint) || endpoint->direction != PHONE_ENDPOINT_INCOMING || endpoint->invited ||
            endpoint->event.state != PHONE_ENDPOINT_REGISTERED ||
            !bounded_message(message, 32768) || message->sock != endpoint->flow ||
            message->tp != SIP_TRANSP_TLS || pl_isset(&message->to.tag) ||
            pl_strcmp(&message->ruri, endpoint->destination) ||
            pl_strcasecmp(&message->ctyp.type, "application") ||
            pl_strcasecmp(&message->ctyp.subtype, "sdp") ||
            !mbuf_get_left(message->mb) || mbuf_get_left(message->mb) > 16384) {
            (void)sip_treply(NULL, uag_sip(), message, 403, "Forbidden");
            return;
        }
        endpoint->invited = true;
        int error = ua_accept(endpoint->agent, message);
        if (error)
            terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, error);
        return;
    }
    struct call *call = bevent_get_call(data);
    if (!call || bevent_get_ua(data) != endpoint->agent)
        return;
    if (event == BEVENT_CALL_REMOTE_SDP) {
        if (!active(endpoint)) {
            bevent_set_error(data, ECANCELED);
            return;
        }
        endpoint->event.media_starting = true;
        if (endpoint->direction == PHONE_ENDPOINT_OUTGOING && endpoint->event.state != PHONE_ENDPOINT_LIVE)
            endpoint->event.state = PHONE_ENDPOINT_ANSWERING;
        emit(endpoint);
        if (!active(endpoint)) {
            bevent_set_error(data, ECANCELED);
            return;
        }
        struct stream *stream = audio_strm(call_audio(call));
        struct sdp_media *media = stream_sdpmedia(stream);
        int error = !media || !sdp_media_has_media(media) ? EPROTO : stream_start_mediaenc(stream);
        if (error || !stream_is_secure(stream)) {
            if (!endpoint->call)
                endpoint->call = mem_ref(call);
            bevent_set_error(data, EPROTO);
            terminal(endpoint, PHONE_ENDPOINT_MEDIA, error ? error : EPROTO);
            return;
        }
        if (endpoint->event.state == PHONE_ENDPOINT_LIVE && endpoint->event.hold_pending) {
            endpoint->event.held = call_is_onhold(call);
            endpoint->event.hold_pending = false;
            endpoint->hold_deadline = 0;
            pthread_mutex_lock(&endpoint->mutex);
            endpoint->hold_command_pending = false;
            endpoint->keypad_ready = !endpoint->event.held && endpoint->event.keypad_available;
            pthread_mutex_unlock(&endpoint->mutex);
            emit(endpoint);
        }
    }
    if (event == BEVENT_CALL_LOCAL_SDP && call_is_onhold(call)) {
        // Hold pauses both media directions. It never substitutes microphone
        // mute, changes its preference, or sends captured audio while held.
        sdp_media_set_ldir(stream_sdpmedia(audio_strm(call_audio(call))), SDP_INACTIVE);
    }
    if (event == BEVENT_CALL_LOCAL_SDP && endpoint->direction == PHONE_ENDPOINT_OUTGOING)
        audio_mute(call_audio(call), endpoint->event.muted);
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    if (event == BEVENT_CALL_LOCAL_SDP && endpoint->direction == PHONE_ENDPOINT_OUTGOING) {
        int error = phone_endpoint_test_audio_media(call);
        if (error) {
            bevent_set_error(data, error);
            terminal(endpoint, PHONE_ENDPOINT_MEDIA, error);
            return;
        }
    }
#endif
    if (event == BEVENT_CALL_REDIRECT)
        terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, EPROTO);
    if (event == BEVENT_CALL_RINGING && active(endpoint) &&
        endpoint->direction == PHONE_ENDPOINT_OUTGOING && endpoint->call == call &&
        call_state(call) == CALL_STATE_RINGING) {
        endpoint->event.state = PHONE_ENDPOINT_RINGING;
        emit(endpoint);
    }
    if (event == BEVENT_CALL_LOCAL_SDP && endpoint->audio == PHONE_ENDPOINT_TEST_INACTIVE_AUDIO) {
        struct sdp_media *audio = stream_sdpmedia(audio_strm(call_audio(call)));
        if (audio)
            sdp_media_set_ldir(audio, SDP_INACTIVE);
    }
    if (event == BEVENT_CALL_INCOMING && active(endpoint)) {
        if (endpoint->call || !endpoint->invited) {
            terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, EPROTO);
            return;
        }
        endpoint->call = mem_ref(call);
        endpoint->event.state = PHONE_ENDPOINT_RINGING;
        emit(endpoint);
    }
    if (event == BEVENT_CALL_ESTABLISHED && active(endpoint)) {
        if (!stream_is_secure(audio_strm(call_audio(call)))) {
            terminal(endpoint, PHONE_ENDPOINT_MEDIA, EPROTO);
            return;
        }
        if (endpoint->event.state != PHONE_ENDPOINT_ANSWERING || !endpoint->authorized) {
            terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, EPROTO);
            return;
        }
        endpoint->event.state = PHONE_ENDPOINT_LIVE;
        const struct sdp_format *format = sdp_media_rformat(
            stream_sdpmedia(audio_strm(call_audio(call))), "telephone-event");
        endpoint->event.keypad_available = format && format->srate == 8000 && format->ch == 1 &&
            format->pt >= 96 && format->pt <= 127 &&
            (!format->params || !strcmp(format->params, "0-15") || !strcmp(format->params, "0-16"));
        pthread_mutex_lock(&endpoint->mutex);
        endpoint->keypad_ready = endpoint->event.keypad_available;
        endpoint->live_ready = true;
        pthread_mutex_unlock(&endpoint->mutex);
        /* 
         * The native dialog follows SIP unless this binding supplies a limit. */
        endpoint->phase_deadline = endpoint->live_ms ? tmr_jiffies() + endpoint->live_ms : 0;
        emit(endpoint);
    }
    if (event == BEVENT_CALL_CLOSED) {
        const char *detail = bevent_get_text(data);
        bool media_failure = detail && (!strcmp(detail, "No common audio or video codecs") ||
            !strcmp(detail, "Wrong address family") || !strcmp(detail, "mediaenc failed"));
        if (endpoint->call == call)
            endpoint->call = mem_deref(endpoint->call);
        terminal(endpoint, media_failure ? PHONE_ENDPOINT_MEDIA : PHONE_ENDPOINT_REMOTE,
            media_failure ? EPROTO : 0);
    }
    if (event == BEVENT_AUDIO_ERROR)
        terminal(endpoint, PHONE_ENDPOINT_AUDIO, EIO);
}

static void dispatch(int identity, void *data, void *argument)
{
    struct phone_endpoint *endpoint = argument;
    (void)identity;
    (void)data;
    pthread_mutex_lock(&endpoint->mutex);
    unsigned pending = endpoint->pending;
    bool muted = endpoint->requested_mute;
    bool held = endpoint->requested_hold;
    bool audio_active = endpoint->requested_audio_active;
    endpoint->pending = 0;
    endpoint->wake_pending = false;
    pthread_mutex_unlock(&endpoint->mutex);
    if (!active(endpoint))
        return;
    if ((pending & COMMAND_AUDIO_ACTIVE) && endpoint->call && endpoint->event.state == PHONE_ENDPOINT_LIVE) {
        struct audio *audio = call_audio(endpoint->call);
        // Reopen the local devices from the negotiated directions after an
        // interruption, including when pause and resume shared a queue wake.
        audio_stop(audio);
        if (audio_active) {
            int error = audio_update(audio);
            if (error) {
                terminal(endpoint, PHONE_ENDPOINT_AUDIO, error);
                return;
            }
        }
    }
    if (pending & COMMAND_ANSWER)
        endpoint->authorized = true;
    if (pending & COMMAND_MUTE) {
        endpoint->event.muted = muted;
        if (endpoint->call)
            audio_mute(call_audio(endpoint->call), muted);
        emit(endpoint);
    }
    if (pending & COMMAND_HOLD) {
        if (!endpoint->call || endpoint->event.state != PHONE_ENDPOINT_LIVE) {
            terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, EPROTO);
            return;
        }
        if (call_is_onhold(endpoint->call) == held) {
            endpoint->event.held = held;
            endpoint->event.hold_pending = false;
            pthread_mutex_lock(&endpoint->mutex);
            endpoint->hold_command_pending = false;
            pthread_mutex_unlock(&endpoint->mutex);
            emit(endpoint);
            return;
        }
        endpoint->event.hold_pending = true;
        endpoint->hold_deadline = tmr_jiffies() + 12000;
        pthread_mutex_lock(&endpoint->mutex);
        endpoint->keypad_ready = false;
        endpoint->digit_count = 0;
        OPENSSL_cleanse(endpoint->digits, sizeof(endpoint->digits));
        pthread_mutex_unlock(&endpoint->mutex);
        emit(endpoint);
        int error = call_hold(endpoint->call, held);
        if (error) terminal(endpoint, PHONE_ENDPOINT_PROTOCOL, error);
    }
    answer(endpoint);
}

static void send_digits(struct phone_endpoint *endpoint, uint64_t now)
{
    if (!endpoint->call || endpoint->event.state != PHONE_ENDPOINT_LIVE ||
        atomic_load(&endpoint->cancelled) || !endpoint->event.keypad_available ||
        endpoint->event.held || endpoint->event.hold_pending)
        return;
    int error = 0;
    if (endpoint->digit_release && now >= endpoint->digit_release) {
        error = call_send_digit(endpoint->call, KEYCODE_REL);
        endpoint->digit_release = 0;
        endpoint->digit_next = now + 80;
    }
    if (!error && !endpoint->digit_release && now >= endpoint->digit_next &&
        audio_txtelev_empty(call_audio(endpoint->call))) {
        char digit = 0;
        pthread_mutex_lock(&endpoint->mutex);
        if (endpoint->digit_count) {
            digit = endpoint->digits[0];
            memmove(endpoint->digits, endpoint->digits + 1, --endpoint->digit_count);
            endpoint->digits[endpoint->digit_count] = 0;
        }
        pthread_mutex_unlock(&endpoint->mutex);
        if (digit) {
            error = call_send_digit(endpoint->call, digit);
            endpoint->digit_release = now + 160;
        }
    }
    if (error) {
        pthread_mutex_lock(&endpoint->mutex);
        endpoint->keypad_ready = false;
        endpoint->digit_count = 0;
        OPENSSL_cleanse(endpoint->digits, sizeof(endpoint->digits));
        pthread_mutex_unlock(&endpoint->mutex);
        endpoint->event.keypad_available = false;
        emit(endpoint);
    }
}

static void tick(void *argument)
{
    struct phone_endpoint *endpoint = argument;
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    phone_endpoint_test_audio_update(endpoint->call);
#endif
    uint64_t now = tmr_jiffies();
    uint64_t phase_now = now;
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    const uint64_t test_advance = atomic_load(&endpoint->test_deadline_advance_ms);
    phase_now += test_advance;
#endif
    if (active(endpoint) && endpoint->hold_deadline && now >= endpoint->hold_deadline)
        terminal(endpoint, PHONE_ENDPOINT_TIMEOUT, ETIMEDOUT);
    if (active(endpoint) && endpoint->phase_deadline && phase_now >= endpoint->phase_deadline)
        terminal(endpoint, PHONE_ENDPOINT_TIMEOUT, ETIMEDOUT);
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    if (test_advance)
        atomic_store(&endpoint->test_deadline_advance_ms, 0);
#endif
    send_digits(endpoint, now);
    answer(endpoint);
    if (endpoint->event.state == PHONE_ENDPOINT_ENDED) {
        if (endpoint->call) {
            struct call *call = endpoint->call;
            endpoint->call = NULL;
            ua_hangup(endpoint->agent, call, 480, "Call ended");
            mem_deref(call);
        }
        if ((mem_nrefs(uag_sip()) == 1 &&
             (!endpoint->connection || !tcp_sendq_used(endpoint->connection))) ||
            now >= endpoint->phase_deadline) {
            re_cancel();
            return;
        }
    }
    tmr_start(&endpoint->timer, 20, tick, endpoint);
}

static int initialize(struct phone_endpoint *endpoint)
{
    log_enable_stdout(false);
    bool loopback = endpoint->audio == PHONE_ENDPOINT_TEST_INACTIVE_AUDIO;
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    loopback = phone_endpoint_test_audio_loopback();
#endif
    const char *configuration = loopback
        ? "sip_transports tls\nsip_listen 127.0.0.1:0\nnet_interface 127.0.0.1\n"
          "net_af ipv4\ncall_accept no\ncall_max_calls 1\n"
        : "sip_transports tls\ncall_accept no\ncall_max_calls 1\n";
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    if (!loopback)
        configuration = "sip_transports tls\nnet_af ipv4\ncall_accept no\ncall_max_calls 1\n";
#endif
    int error = conf_configure_buf((const uint8_t *)configuration, strlen(configuration));
    if (error)
        return error;
    conf_config()->sip.reg_filt = 1U << SIP_TRANSP_TLS;
    conf_config()->sip.tls_resume = TLS_RESUMPTION_NONE;
    conf_config()->sip.verify_server = true;
    /* Keep telephone speech responsive. Start below the ordinary 20 ms
     * G.711 packet interval and let Baresip grow the reordering delay only
     * on observed late arrivals. The playback queue needs at least one
     * frame; retain room for the supported 60 ms negotiated packet size. */
    conf_config()->avt.audio.jbtype = JBUF_ADAPTIVE;
    conf_config()->avt.audio.jbuf_del.min = 10;
    conf_config()->avt.audio.jbuf_del.max = 100;
    conf_config()->audio.buffer.min = 20;
    conf_config()->audio.buffer.max = 60;
    error = baresip_init(conf_config());
    if (!error)
        error = net_set_dnsc(baresip_network(), NULL);
    if (!error)
        error = ua_init("Basstok-native", false, false, true);
    if (!error)
        error = tls_set_server_trust_pem(uag_tls(), endpoint->certificate, strlen(endpoint->certificate));
    if (!error)
        error = module_load("", "g711");
    if (!error)
        error = module_load("", "srtp");
    if (!error && endpoint->audio == PHONE_ENDPOINT_PLATFORM_AUDIO) {
#ifdef PHONE_ENDPOINT_TEST_AUDIO
        error = phone_endpoint_test_audio_init();
#else
#if defined(__ANDROID__)
        const char *module = "opensles";
#elif defined(__APPLE__)
        const char *module = "audiounit";
#else
        const char *module = NULL;
#endif
        if (!module)
            return ENOTSUP;
        str_ncpy(conf_config()->audio.src_mod, module, sizeof(conf_config()->audio.src_mod));
        str_ncpy(conf_config()->audio.play_mod, module, sizeof(conf_config()->audio.play_mod));
        error = module_load("", module);
#endif
    }
    char account[448];
    /* */
    re_snprintf(account, sizeof(account), "<%s>;regint=0;100rel=no;check_origin=no;mediaenc=srtp-mand;audio_codecs=PCMU/8000/1,PCMA/8000/1",
                endpoint->account);
    if (!error)
        error = ua_alloc(&endpoint->agent, account);
    if (!error) {
        account_set_sip_autoanswer(ua_account(endpoint->agent), false);
        error = account_set_answermode(ua_account(endpoint->agent), ANSWERMODE_MANUAL);
    }
    if (!error)
        error = account_set_dtmfmode(ua_account(endpoint->agent), DTMFMODE_RTP_EVENT);
    if (!error) {
        error = bevent_register(native_event, endpoint);
        endpoint->event_registered = !error;
    }
    if (!error)
        error = sip_listen(&endpoint->responses, uag_sip(), false, registration_response, endpoint);
    if (!error)
        sip_set_trace_handler(uag_sip(), trace);
    return error;
}

static void *worker(void *argument)
{
    struct phone_endpoint *endpoint = argument;
    current_endpoint = endpoint;
    int error = libre_init();
    bool libre_ready = !error;
    if (!error && active(endpoint))
        error = initialize(endpoint);
    pthread_mutex_lock(&endpoint->mutex);
    if (!error && endpoint->event.state != PHONE_ENDPOINT_ENDED)
        error = mqueue_alloc(&endpoint->commands, dispatch, endpoint);
    pthread_mutex_unlock(&endpoint->mutex);
    if (!error && active(endpoint)) {
        endpoint->setup_deadline = tmr_jiffies() + endpoint->setup_ms;
        endpoint->phase_deadline = tmr_jiffies() +
            (endpoint->setup_ms < 5000 ? endpoint->setup_ms : 5000);
        emit(endpoint);
        dispatch(0, NULL, endpoint);
        struct mbuf *buffer = mbuf_alloc(2048);
        error = buffer ? 0 : ENOMEM;
        if (!error && active(endpoint))
            error = sip_send_conn(uag_sip(), NULL, SIP_TRANSP_TLS, &endpoint->peer,
                                  endpoint->hostname, buffer, connected, endpoint);
        mem_deref(buffer);
        if (!error) {
            tmr_start(&endpoint->timer, 20, tick, endpoint);
            error = re_main(NULL);
        }
    }
    if (endpoint->event.state != PHONE_ENDPOINT_ENDED)
        terminal(endpoint, PHONE_ENDPOINT_TRANSPORT, error ? error : ECONNRESET);
    pthread_mutex_lock(&endpoint->mutex);
    endpoint->accepting = false;
    endpoint->commands = mem_deref(endpoint->commands);
    pthread_mutex_unlock(&endpoint->mutex);
    endpoint->cleaning = true;
    tmr_cancel(&endpoint->timer);
    if (endpoint->event_registered)
        bevent_unregister(native_event);
    endpoint->keepalive = mem_deref(endpoint->keepalive);
    if (uag_sip()) {
        sip_set_trace_handler(uag_sip(), NULL);
        sip_pinned_close(uag_sip());
    }
    endpoint->responses = mem_deref(endpoint->responses);
    endpoint->flow = mem_deref(endpoint->flow);
    endpoint->connection = mem_deref(endpoint->connection);
    endpoint->call = mem_deref(endpoint->call);
    ua_stop_all(true);
    ua_close();
#ifdef PHONE_ENDPOINT_TEST_AUDIO
    phone_endpoint_test_audio_close();
#endif
    mod_close();
    baresip_close();
    conf_close();
    if (libre_ready)
        libre_close();
    current_endpoint = NULL;
    return NULL;
}

static bool hex_identity(const char *text)
{
    if (!text || strnlen(text, 65) != 64)
        return false;
    for (size_t offset = 0; offset < 64; ++offset)
        if (!((text[offset] >= '0' && text[offset] <= '9') ||
              (text[offset] >= 'a' && text[offset] <= 'f')))
            return false;
    return true;
}

static int copy_config(struct phone_endpoint *endpoint,
                       const struct phone_endpoint_config *config)
{
    if (!config || !hex_identity(config->call_id) || !hex_identity(config->answer_token) ||
        !config->registrar_uri || strnlen(config->registrar_uri, 320) >= 320 ||
        !config->tls_certificate_pem || !*config->tls_certificate_pem ||
        strnlen(config->tls_certificate_pem, 16385) > 16384 ||
        !config->resolved_peer_address || strnlen(config->resolved_peer_address, 64) >= 64 ||
        (config->direction != PHONE_ENDPOINT_INCOMING && config->direction != PHONE_ENDPOINT_OUTGOING) ||
        config->setup_timeout_ms > (config->direction == PHONE_ENDPOINT_OUTGOING ? 45000U : 90000U) ||
        config->live_timeout_ms > 14400000 ||
        (config->audio != PHONE_ENDPOINT_PLATFORM_AUDIO && config->audio != PHONE_ENDPOINT_TEST_INACTIVE_AUDIO))
        return EINVAL;
    const char *uri = config->registrar_uri;
    if (strncmp(uri, "sips:", 5))
        return EINVAL;
    const char *port = strchr(uri + 5, ':');
    if (!port || port == uri + 5 || (size_t)(port - uri - 5) >= sizeof(endpoint->hostname))
        return EINVAL;
    size_t hostname_length = (size_t)(port - uri - 5);
    for (size_t offset = 0; offset < hostname_length; ++offset) {
        char byte = uri[5 + offset];
        if (!((byte >= 'a' && byte <= 'z') || (byte >= '0' && byte <= '9') || byte == '.' || byte == '-'))
            return EINVAL;
    }
    memcpy(endpoint->hostname, uri + 5, hostname_length);
    struct sa numeric;
    if (!sa_set_str(&numeric, endpoint->hostname, 0))
        return EINVAL;
    unsigned number = 0;
    if (strlen(port + 1) > 5 || !port[1] || port[1] == '0')
        return EINVAL;
    for (++port; *port; ++port) {
        if (*port < '0' || *port > '9')
            return EINVAL;
        number = number * 10 + (unsigned)(*port - '0');
    }
    if (!number || number > 65535 ||
        sa_set_str(&endpoint->peer, config->resolved_peer_address, (uint16_t)number))
        return EINVAL;
    strcpy(endpoint->call_id, config->call_id);
    strcpy(endpoint->token, config->answer_token);
    strcpy(endpoint->registrar, uri);
    re_snprintf(endpoint->account, sizeof(endpoint->account), "sip:%s@%s", endpoint->call_id, endpoint->hostname);
    re_snprintf(endpoint->destination, sizeof(endpoint->destination), "sips:%s@%s", endpoint->call_id, endpoint->hostname);
    endpoint->certificate = strdup(config->tls_certificate_pem);
    if (!endpoint->certificate)
        return ENOMEM;
    uint8_t random[16];
    if (RAND_bytes(random, sizeof(random)) != 1)
        return EIO;
    re_snprintf(endpoint->tag, sizeof(endpoint->tag), "%w", random, sizeof(random));
    endpoint->sequence = 1;
    endpoint->audio = config->audio;
    endpoint->direction = config->direction;
    endpoint->event.muted = config->initial_muted;
    endpoint->requested_mute = config->initial_muted;
    endpoint->setup_ms = config->setup_timeout_ms ? config->setup_timeout_ms :
        config->direction == PHONE_ENDPOINT_OUTGOING ? 45000 : 15000;
    endpoint->live_ms = config->live_timeout_ms;
    return 0;
}

int phone_endpoint_create(struct phone_endpoint **output,
    const struct phone_endpoint_config *config, phone_endpoint_event_h *handler, void *argument)
{
    if (!output || *output || !handler)
        return EINVAL;
    if (atomic_exchange(&owned, true))
        return EBUSY;
    struct phone_endpoint *endpoint = calloc(1, sizeof(*endpoint));
    int error = endpoint ? copy_config(endpoint, config) : ENOMEM;
    bool mutex_ready = false;
    if (!error) {
        error = pthread_mutex_init(&endpoint->mutex, NULL);
        mutex_ready = !error;
    }
    if (!error) {
        endpoint->handler = handler;
        endpoint->argument = argument;
        endpoint->accepting = true;
        atomic_init(&endpoint->cancelled, false);
#ifdef PHONE_ENDPOINT_TEST_AUDIO
        atomic_init(&endpoint->test_deadline_advance_ms, 0);
#endif
        *output = endpoint;
        error = pthread_create(&endpoint->thread, NULL, worker, endpoint);
    }
    if (!error)
        return 0;
    *output = NULL;
    if (endpoint) {
        if (mutex_ready)
            pthread_mutex_destroy(&endpoint->mutex);
        free(endpoint->certificate);
        OPENSSL_cleanse(endpoint, sizeof(*endpoint));
        free(endpoint);
    }
    atomic_store(&owned, false);
    return error;
}

static int command(struct phone_endpoint *endpoint, unsigned command, bool enabled)
{
    if (!endpoint)
        return EINVAL;
    pthread_mutex_lock(&endpoint->mutex);
    int error = !endpoint->accepting || atomic_load(&endpoint->cancelled) ? ECANCELED : 0;
    if (!error && (command == COMMAND_AUDIO_ACTIVE || command == COMMAND_HOLD) && !endpoint->live_ready)
        error = ENOTSUP;
    if (!error && command == COMMAND_HOLD) {
        if (endpoint->hold_command_pending) error = EBUSY;
        else {
            endpoint->hold_command_pending = true;
            endpoint->requested_hold = enabled;
        }
    }
    if (!error) {
        if (command == COMMAND_HANGUP)
            atomic_store(&endpoint->cancelled, true);
        if (command == COMMAND_MUTE)
            endpoint->requested_mute = enabled;
        if (command == COMMAND_AUDIO_ACTIVE)
            endpoint->requested_audio_active = enabled;
        endpoint->pending |= command;
        if (endpoint->commands && !endpoint->wake_pending) {
            error = mqueue_push(endpoint->commands, 0, NULL);
            endpoint->wake_pending = !error;
            if (error)
                atomic_store(&endpoint->cancelled, true);
        }
    }
    pthread_mutex_unlock(&endpoint->mutex);
    return error;
}

int phone_endpoint_answer(struct phone_endpoint *endpoint)
{
    return command(endpoint, COMMAND_ANSWER, false);
}

int phone_endpoint_mute(struct phone_endpoint *endpoint, bool muted)
{
    return command(endpoint, COMMAND_MUTE, muted);
}

int phone_endpoint_hold(struct phone_endpoint *endpoint, bool held)
{
    return command(endpoint, COMMAND_HOLD, held);
}

int phone_endpoint_set_audio_active(struct phone_endpoint *endpoint, bool active)
{
    return command(endpoint, COMMAND_AUDIO_ACTIVE, active);
}

/* */
int phone_endpoint_digits(struct phone_endpoint *endpoint, const char *digits)
{
    if (!endpoint || !digits)
        return EINVAL;
    size_t count = strnlen(digits, sizeof(endpoint->digits) + 1);
    if (!count || count > sizeof(endpoint->digits))
        return EINVAL;
    for (size_t offset = 0; offset < count; ++offset)
        if (!strchr("0123456789*#", digits[offset]))
            return EINVAL;
    pthread_mutex_lock(&endpoint->mutex);
    int error = !endpoint->accepting || atomic_load(&endpoint->cancelled) ? ECANCELED :
        !endpoint->keypad_ready ? ENOTSUP :
        count > sizeof(endpoint->digits) - endpoint->digit_count ? EBUSY : 0;
    if (!error) {
        memcpy(endpoint->digits + endpoint->digit_count, digits, count);
        endpoint->digit_count += count;
    }
    pthread_mutex_unlock(&endpoint->mutex);
    return error;
}

int phone_endpoint_hangup(struct phone_endpoint *endpoint)
{
    return command(endpoint, COMMAND_HANGUP, false);
}

int phone_endpoint_destroy(struct phone_endpoint **output)
{
    if (!output || !*output)
        return 0;
    struct phone_endpoint *endpoint = *output;
    if (current_endpoint == endpoint)
        return EDEADLK;
    (void)phone_endpoint_hangup(endpoint);
    int error = pthread_join(endpoint->thread, NULL);
    if (error)
        return error;
    *output = NULL;
    pthread_mutex_destroy(&endpoint->mutex);
    free(endpoint->certificate);
    OPENSSL_cleanse(endpoint, sizeof(*endpoint));
    free(endpoint);
    atomic_store(&owned, false);
    return 0;
}
