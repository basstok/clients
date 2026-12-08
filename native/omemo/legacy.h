/* Copyright (c) Basstok contributors. SPDX-License-Identifier: MIT */
#ifndef BASSTOK_LEGACY_OMEMO_H
#define BASSTOK_LEGACY_OMEMO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    BasstokOmemoPublicKey = 33,
    BasstokOmemoSignature = 64,
    BasstokOmemoPreKeys = 100,
    BasstokOmemoMaxState = 128 * 1024,
    BasstokOmemoMaxSkippedKeys = 64,
    BasstokOmemoMaxKey = 2048,
    BasstokOmemoMaxBody = 64 * 1024,
    BasstokOmemoIv = 12,
    BasstokOmemoLegacyIv = 16,
};

struct basstok_omemo_bundle {
    uint8_t identity[BasstokOmemoPublicKey];
    uint32_t signed_id;
    uint8_t signed_key[BasstokOmemoPublicKey];
    uint8_t signature[BasstokOmemoSignature];
    uint32_t prekey_ids[BasstokOmemoPreKeys];
    uint8_t prekeys[BasstokOmemoPreKeys][BasstokOmemoPublicKey];
};

struct basstok_omemo_bob {
    uint32_t signed_id;
    uint8_t signed_key[BasstokOmemoPublicKey];
    uint8_t signature[BasstokOmemoSignature];
    uint32_t prekey_id;
    uint8_t prekey[BasstokOmemoPublicKey];
};

struct basstok_omemo_key {
    uint8_t bytes[BasstokOmemoMaxKey];
    size_t size;
    bool prekey;
};

struct basstok_omemo;

/* A transaction handles one already-authorized peer device and its bounded
 * active/inactive sessions. Persist snapshots only after successful checks.
 * A successful prekey receive can change the store even when a peer exists. */
struct basstok_omemo *basstok_omemo_open(const uint8_t *store, size_t store_size,
                                       const uint8_t *state, size_t state_size);
void basstok_omemo_close(struct basstok_omemo *state);
size_t basstok_omemo_save_store(const struct basstok_omemo *state, uint8_t *out, size_t capacity);
size_t basstok_omemo_save_peer(const struct basstok_omemo *state, uint8_t *out, size_t capacity);
int basstok_omemo_bundle(const struct basstok_omemo *state, struct basstok_omemo_bundle *out);
int basstok_omemo_encrypt(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                         const struct basstok_omemo_bob *first, const uint8_t *body, size_t body_size,
                         uint8_t *payload, uint8_t iv[BasstokOmemoIv], struct basstok_omemo_key *key);

/* Every selected device wraps the same group payload key in its own ratchet.
 * Keep this opaque payload in memory only until all wraps have been staged. */
struct basstok_omemo_payload;
struct basstok_omemo_payload *basstok_omemo_create_payload(const uint8_t *body, size_t size,
                                                          uint8_t *ciphertext, uint8_t iv[BasstokOmemoIv]);
void basstok_omemo_close_payload(struct basstok_omemo_payload *payload);
int basstok_omemo_wrap_payload(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                              const struct basstok_omemo_bob *first, const struct basstok_omemo_payload *payload,
                              struct basstok_omemo_key *key);
int basstok_omemo_decrypt(struct basstok_omemo *state, const uint8_t identity[BasstokOmemoPublicKey],
                         const uint8_t *payload, size_t payload_size, const uint8_t *iv, size_t iv_size,
                         const struct basstok_omemo_key *key, uint8_t *body,
                         struct basstok_omemo_key *heartbeat);

#endif
