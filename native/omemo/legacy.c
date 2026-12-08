/* Copyright (c) Basstok contributors. SPDX-License-Identifier: MIT */
#include "legacy.h"
#include "omemo0.h"

#include <openssl/crypto.h>
#include <openssl/rand.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

struct peer_state {
    struct omemo0Session session;
    size_t count;
    struct omemo0MessageKey skipped[BasstokOmemoMaxSkippedKeys];
};

/* One outgoing initial session and its simultaneously authenticated incoming
 * session fit without discarding a pending send or growing archived state. */
enum { PeerSessions = 2 };
_Static_assert(PeerSessions * sizeof(struct peer_state) < BasstokOmemoMaxState,
               "The active and inactive sessions must fit the encrypted peer row");

struct basstok_omemo {
    struct omemo0Store store;
    /* Active first, then the most recently authenticated inactive sessions. */
    struct peer_state peers[PeerSessions];
    size_t peer_count;
};

struct basstok_omemo_payload {
    uint8_t key[OMEMO0_KEYSIZE];
};

enum { CounterBytes = 4, SkippedKeyBytes = CounterBytes + 2 * OMEMO0_KEYSIZE };
static const uint8_t peer_set_format[CounterBytes] = {'B', 'S', 'M', '2'};
_Static_assert(BasstokOmemoPreKeys == OMEMO0_NUMPREKEYS, "Bundle format must include every prekey");
_Static_assert(sizeof(((struct omemo0KeyMessage *)0)->p) <= BasstokOmemoMaxKey,
               "Envelope size must match the pinned implementation");
static _Thread_local struct peer_state *receiving;
static pthread_once_t callbacks = PTHREAD_ONCE_INIT;

static int random_bytes(void *bytes, size_t size) {
    return RAND_priv_bytes_ex(NULL, bytes, size, 0) == 1 ? 0 : OMEMO0_ERANDOM;
}

static int load_skipped_key(struct omemo0Session *session, struct omemo0MessageKey *key) {
    if (!receiving || session != &receiving->session) return OMEMO0_ESTATE;
    for (size_t i = 0; i < receiving->count; ++i) {
        struct omemo0MessageKey *entry = &receiving->skipped[i];
        if (entry->nr == key->nr && !memcmp(entry->dh, key->dh, sizeof(entry->dh))) {
            memcpy(key->mk, entry->mk, sizeof(entry->mk));
            --receiving->count;
            memmove(entry, entry + 1, (receiving->count - i) * sizeof(*entry));
            OPENSSL_cleanse(&receiving->skipped[receiving->count], sizeof(*entry));
            return 0;
        }
    }
    return 1;
}

static int store_skipped_key(struct omemo0Session *session, const struct omemo0MessageKey *key,
                             uint64_t remaining) {
    if (!receiving || session != &receiving->session) return OMEMO0_ESTATE;
    if (remaining > BasstokOmemoMaxSkippedKeys - receiving->count ||
        receiving->count == BasstokOmemoMaxSkippedKeys) return OMEMO0_EUSER;
    receiving->skipped[receiving->count++] = *key;
    return 0;
}

static void install_callbacks(void) {
    omemo0SetCallbacks(load_skipped_key, store_skipped_key, random_bytes);
}

static bool matches_identity(const struct omemo0Session *session, const uint8_t *identity) {
    return identity[0] == 5 && !CRYPTO_memcmp(identity + 1, session->remoteidentity, OMEMO0_KEYSIZE);
}

static uint32_t read_integer(const uint8_t *in) {
    return (uint32_t)in[0] << 24 | (uint32_t)in[1] << 16 | (uint32_t)in[2] << 8 | in[3];
}

static void write_integer(uint8_t *out, uint32_t number) {
    out[0] = (uint8_t)(number >> 24);
    out[1] = (uint8_t)(number >> 16);
    out[2] = (uint8_t)(number >> 8);
    out[3] = (uint8_t)number;
}

static bool load_peer(const struct omemo0Store *store, struct peer_state *peer,
                      const uint8_t *input, size_t size) {
    if (size < CounterBytes) return false;
    const size_t session_size = read_integer(input);
    if (session_size > size - CounterBytes) return false;
    const size_t skipped_bytes = size - CounterBytes - session_size;
    if (skipped_bytes % SkippedKeyBytes || skipped_bytes / SkippedKeyBytes > BasstokOmemoMaxSkippedKeys ||
        omemo0DeserializeSession(input + CounterBytes, session_size, &peer->session) ||
        !peer->session.init ||
        CRYPTO_memcmp(store->identity.pub, peer->session.identity, OMEMO0_KEYSIZE)) return false;
    peer->count = skipped_bytes / SkippedKeyBytes;
    const uint8_t *item = input + CounterBytes + session_size;
    for (size_t i = 0; i < peer->count; ++i, item += SkippedKeyBytes) {
        struct omemo0MessageKey *key = &peer->skipped[i];
        key->nr = read_integer(item);
        memcpy(key->dh, item + CounterBytes, OMEMO0_KEYSIZE);
        memcpy(key->mk, item + CounterBytes + OMEMO0_KEYSIZE, OMEMO0_KEYSIZE);
    }
    return true;
}

static bool load_peers(struct basstok_omemo *state, const uint8_t *input, size_t size) {
    if (!size) return true;
    if (!input || size < CounterBytes || size > BasstokOmemoMaxState) return false;
    if (memcmp(input, peer_set_format, sizeof(peer_set_format))) {
        state->peer_count = 1;
        return load_peer(&state->store, &state->peers[0], input, size);
    }
    if (size < 2 * CounterBytes) return false;
    state->peer_count = read_integer(input + CounterBytes);
    if (state->peer_count < 2 || state->peer_count > PeerSessions) return false;
    size_t offset = 2 * CounterBytes;
    for (size_t i = 0; i < state->peer_count; ++i) {
        if (size - offset < CounterBytes) return false;
        const size_t length = read_integer(input + offset);
        offset += CounterBytes;
        if (length > size - offset || !load_peer(&state->store, &state->peers[i], input + offset, length) ||
            CRYPTO_memcmp(state->peers[0].session.remoteidentity, state->peers[i].session.remoteidentity,
                          OMEMO0_KEYSIZE)) return false;
        offset += length;
    }
    return offset == size;
}

struct basstok_omemo *basstok_omemo_open(const uint8_t *store, size_t store_size,
                                       const uint8_t *peer, size_t peer_size) {
    if (store_size > BasstokOmemoMaxState || (store_size && !store) || (peer_size && !store_size) ||
        pthread_once(&callbacks, install_callbacks)) return NULL;
    struct basstok_omemo *state = calloc(1, sizeof(*state));
    if (!state) return NULL;
    int status = store_size ? omemo0DeserializeStore(store, store_size, &state->store)
                            : omemo0SetupStore(&state->store);
    if (status || !state->store.init || !load_peers(state, peer, peer_size)) {
        basstok_omemo_close(state);
        return NULL;
    }
    return state;
}

void basstok_omemo_close(struct basstok_omemo *state) {
    if (!state) return;
    OPENSSL_cleanse(state, sizeof(*state));
    free(state);
}

size_t basstok_omemo_save_store(const struct basstok_omemo *state, uint8_t *out, size_t capacity) {
    const size_t size = omemo0GetSerializedStoreSize(&state->store);
    if (capacity >= size) omemo0SerializeStore(out, &state->store);
    return size;
}

static size_t save_peer(const struct peer_state *peer, uint8_t *out, size_t capacity) {
    const size_t session_size = omemo0GetSerializedSessionSize(&peer->session);
    const size_t size = CounterBytes + session_size + peer->count * SkippedKeyBytes;
    if (capacity >= size) {
        write_integer(out, (uint32_t)session_size);
        omemo0SerializeSession(out + CounterBytes, &peer->session);
        uint8_t *item = out + CounterBytes + session_size;
        for (size_t i = 0; i < peer->count; ++i, item += SkippedKeyBytes) {
            const struct omemo0MessageKey *key = &peer->skipped[i];
            write_integer(item, key->nr);
            memcpy(item + CounterBytes, key->dh, OMEMO0_KEYSIZE);
            memcpy(item + CounterBytes + OMEMO0_KEYSIZE, key->mk, OMEMO0_KEYSIZE);
        }
    }
    return size;
}

size_t basstok_omemo_save_peer(const struct basstok_omemo *state, uint8_t *out, size_t capacity) {
    if (!state->peer_count) return 0;
    if (state->peer_count == 1) return save_peer(&state->peers[0], out, capacity);
    size_t lengths[PeerSessions];
    size_t size = 2 * CounterBytes;
    for (size_t i = 0; i < state->peer_count; ++i) {
        lengths[i] = save_peer(&state->peers[i], NULL, 0);
        size += CounterBytes + lengths[i];
    }
    if (capacity >= size) {
        memcpy(out, peer_set_format, sizeof(peer_set_format));
        write_integer(out + CounterBytes, (uint32_t)state->peer_count);
        size_t offset = 2 * CounterBytes;
        for (size_t i = 0; i < state->peer_count; ++i) {
            write_integer(out + offset, (uint32_t)lengths[i]);
            offset += CounterBytes;
            save_peer(&state->peers[i], out + offset, lengths[i]);
            offset += lengths[i];
        }
    }
    return size;
}

int basstok_omemo_bundle(const struct basstok_omemo *state, struct basstok_omemo_bundle *out) {
    const struct omemo0Store *store = &state->store;
    omemo0SerializeKey(out->identity, store->identity.pub);
    out->signed_id = store->cursignedprekey.id;
    omemo0SerializeKey(out->signed_key, store->cursignedprekey.kp.pub);
    memcpy(out->signature, store->cursignedprekey.sig, sizeof(out->signature));
    for (size_t i = 0; i < BasstokOmemoPreKeys; ++i) {
        out->prekey_ids[i] = store->prekeys[i].id;
        omemo0SerializeKey(out->prekeys[i], store->prekeys[i].kp.pub);
    }
    return 0;
}

static void copy_key(struct basstok_omemo_key *out, const struct omemo0KeyMessage *source) {
    memcpy(out->bytes, source->p, source->n);
    out->size = source->n;
    out->prekey = source->isprekey;
}

static int consume_prekey(struct omemo0Store *store, uint32_t id) {
    if (!id) return OMEMO0_ESTORE;
    for (size_t i = 0; i < BasstokOmemoPreKeys; ++i) {
        if (store->prekeys[i].id != id) continue;
        OPENSSL_cleanse(&store->prekeys[i], sizeof(store->prekeys[i]));
        return omemo0RefillPreKeys(store);
    }
    return OMEMO0_ESTORE;
}

static int wrap_key(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                    const struct basstok_omemo_bob *first, const uint8_t payload_key[OMEMO0_KEYSIZE],
                    struct basstok_omemo_key *out) {
    if (identity[0] != 5) return OMEMO0_EPARAM;
    struct omemo0Session candidate = state->peers[0].session;
    struct omemo0KeyMessage envelope = {0};
    int status = 0;
    if (!candidate.init) {
        if (!first || !first->signed_id || !first->prekey_id || first->signed_key[0] != 5 || first->prekey[0] != 5)
            status = OMEMO0_EPARAM;
        else status = omemo0InitiateSession(&candidate, &state->store, first->signature, first->signed_key,
                                            identity, first->prekey, first->signed_id, first->prekey_id);
    }
    if (!status && !matches_identity(&candidate, identity)) status = OMEMO0_EUSER;
    if (!status) status = omemo0EncryptKey(&candidate, &envelope, payload_key, OMEMO0_KEYSIZE);
    if (!status) {
        state->peers[0].session = candidate;
        if (!state->peer_count) state->peer_count = 1;
        copy_key(out, &envelope);
    }
    OPENSSL_cleanse(&candidate, sizeof(candidate));
    return status;
}

int basstok_omemo_encrypt(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                         const struct basstok_omemo_bob *first, const uint8_t *body, size_t body_size,
                         uint8_t *ciphertext, uint8_t iv[BasstokOmemoIv], struct basstok_omemo_key *out) {
    if (!body_size || body_size > BasstokOmemoMaxBody || identity[0] != 5) return OMEMO0_EPARAM;
    struct basstok_omemo_payload payload = {0};
    int status = omemo0EncryptMessage(ciphertext, payload.key, iv, body, body_size);
    if (!status) status = wrap_key(state, identity, first, payload.key, out);
    OPENSSL_cleanse(&payload, sizeof(payload));
    return status;
}

struct basstok_omemo_payload *basstok_omemo_create_payload(const uint8_t *body, size_t size,
                                                          uint8_t *ciphertext, uint8_t iv[BasstokOmemoIv]) {
    if (!body || !size || size > BasstokOmemoMaxBody || !ciphertext || !iv) return NULL;
    struct basstok_omemo_payload *payload = calloc(1, sizeof(*payload));
    if (!payload) return NULL;
    if (!pthread_once(&callbacks, install_callbacks) &&
        !omemo0EncryptMessage(ciphertext, payload->key, iv, body, size)) return payload;
    basstok_omemo_close_payload(payload);
    return NULL;
}

void basstok_omemo_close_payload(struct basstok_omemo_payload *payload) {
    if (!payload) return;
    OPENSSL_cleanse(payload, sizeof(*payload));
    free(payload);
}

int basstok_omemo_wrap_payload(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                              const struct basstok_omemo_bob *first, const struct basstok_omemo_payload *payload,
                              struct basstok_omemo_key *out) {
    if (!state || !identity || !payload || !out) return OMEMO0_EPARAM;
    return wrap_key(state, identity, first, payload->key, out);
}

static int decrypt_peer(struct basstok_omemo *state, struct peer_state *candidate,
                        const uint8_t identity[BasstokOmemoPublicKey], const uint8_t *payload, size_t payload_size,
                        const uint8_t *iv, size_t iv_size, const struct basstok_omemo_key *key,
                        uint8_t *body, struct omemo0KeyMessage *response) {
    const bool new_session = !candidate->session.init;
    *response = (struct omemo0KeyMessage){0};
    uint8_t payload_key[OMEMO0_KEYSIZE] = {0};
    size_t key_size = sizeof(payload_key);
    receiving = candidate;
    int status = omemo0DecryptKey(&candidate->session, &state->store, payload_key, &key_size,
                                 key->prekey, key->bytes, key->size);
    receiving = NULL;
    if (!status && !matches_identity(&candidate->session, identity)) status = OMEMO0_EUSER;
    if (!status && !payload_size && key_size != 16 && key_size != 32) status = OMEMO0_EPARAM;
    if (!status && payload_size && iv_size == BasstokOmemoIv)
        status = omemo0DecryptMessage(body, payload_key, key_size, iv, payload, payload_size);
    if (!status && payload_size && iv_size == BasstokOmemoLegacyIv)
        status = omemo0DecryptMessage16(body, payload_key, key_size, iv, payload, payload_size);
    if (!status && payload_size) status = omemo0Heartbeat(&candidate->session, &state->store, response);
    if (!status && new_session && key->prekey) {
        struct omemo0Store device = state->store;
        status = consume_prekey(&device, candidate->session.usedpk_id);
        if (!status) state->store = device;
        OPENSSL_cleanse(&device, sizeof(device));
    }
    OPENSSL_cleanse(payload_key, sizeof(payload_key));
    if (status) OPENSSL_cleanse(body, payload_size);
    return status;
}

static bool has_provisional_session(const struct basstok_omemo *state) {
    // The pinned public session struct retains both prekey IDs while its
    // outbound first exchange is waiting for an authenticated response.
    for (size_t i = 0; i < state->peer_count; ++i) {
        const struct omemo0Session *session = &state->peers[i].session;
        if (session->usedspk_id && session->usedpk_id) return true;
    }
    return false;
}

int basstok_omemo_decrypt(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                         const uint8_t *payload, size_t payload_size, const uint8_t *iv, size_t iv_size,
                         const struct basstok_omemo_key *key, uint8_t *body,
                         struct basstok_omemo_key *heartbeat) {
    if (receiving || !key->size || key->size > BasstokOmemoMaxKey ||
        payload_size > BasstokOmemoMaxBody || (iv_size != BasstokOmemoIv && iv_size != BasstokOmemoLegacyIv))
        return OMEMO0_EPARAM;
    if (state->peer_count && !matches_identity(&state->peers[0].session, identity)) return OMEMO0_EUSER;
    struct peer_state candidate = {0};
    struct omemo0KeyMessage response = {0};
    const bool resolving_crossed_first = state->peer_count == PeerSessions && has_provisional_session(state);
    size_t index = 0;
    int status = OMEMO0_ESTATE;
    for (; index < state->peer_count; ++index) {
        candidate = state->peers[index];
        status = decrypt_peer(state, &candidate, identity, payload, payload_size, iv, iv_size, key, body, &response);
        if (!status) break;
    }
    if (status && key->prekey && payload_size && index < PeerSessions &&
        (!state->peer_count || has_provisional_session(state))) {
        OPENSSL_cleanse(&candidate, sizeof(candidate));
        status = decrypt_peer(state, &candidate, identity, payload, payload_size, iv, iv_size, key, body, &response);
        if (!status) ++state->peer_count;
    }
    if (!status) {
        /* A delayed prekey under the other concurrent session is useful to
         * the archive, but let the first authenticated non-prekey response
         * select it for new sending. */
        if (resolving_crossed_first && key->prekey && index && !response.n) {
            state->peers[index] = candidate;
        } else {
            memmove(state->peers + 1, state->peers, index * sizeof(*state->peers));
            state->peers[0] = candidate;
        }
        copy_key(heartbeat, &response);
    }
    OPENSSL_cleanse(&response, sizeof(response));
    OPENSSL_cleanse(&candidate, sizeof(candidate));
    return status;
}
