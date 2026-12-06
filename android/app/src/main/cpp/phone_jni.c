#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include "endpoint.h"

struct android_endpoint {
    struct phone_endpoint *endpoint;
    JavaVM *vm;
    jobject owner;
    jmethodID event;
};

static void event_handler(const struct phone_endpoint_event *event, void *argument)
{
    struct android_endpoint *owner = argument;
    JNIEnv *env = NULL;
    bool attached = false;
    if ((*owner->vm)->GetEnv(owner->vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*owner->vm)->AttachCurrentThread(owner->vm, &env, NULL) != JNI_OK) {
            phone_endpoint_hangup(owner->endpoint);
            return;
        }
        attached = true;
    }
    (*env)->CallVoidMethod(env, owner->owner, owner->event,
        (jint)event->state, (jint)event->reason, (jint)event->error, (jboolean)event->muted);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        phone_endpoint_hangup(owner->endpoint);
    }
    if (attached)
        (*owner->vm)->DetachCurrentThread(owner->vm);
}

JNIEXPORT jlong JNICALL Java_com_basstok_app_JniPhoneEndpoint_create(
    JNIEnv *env, jobject self, jstring call_id, jstring registrar, jstring token, jstring certificate, jstring address,
    jboolean outgoing, jint setup_timeout_ms)
{
    if (setup_timeout_ms <= 0 || setup_timeout_ms > (outgoing ? 45000 : 90000)) return 0;
    struct android_endpoint *owner = calloc(1, sizeof(*owner));
    if (!owner) return 0;
    (*env)->GetJavaVM(env, &owner->vm);
    owner->owner = (*env)->NewGlobalRef(env, self);
    if (owner->owner) {
        jclass type = (*env)->GetObjectClass(env, self);
        if (type) {
            owner->event = (*env)->GetMethodID(env, type, "onNativeEvent", "(IIIZ)V");
            (*env)->DeleteLocalRef(env, type);
        }
    }
    if (!owner->owner || !owner->event) {
        if (owner->owner) (*env)->DeleteGlobalRef(env, owner->owner);
        free(owner);
        return 0;
    }
    const char *id_bytes = (*env)->GetStringUTFChars(env, call_id, NULL);
    const char *registrar_bytes = id_bytes ? (*env)->GetStringUTFChars(env, registrar, NULL) : NULL;
    const char *token_bytes = registrar_bytes ? (*env)->GetStringUTFChars(env, token, NULL) : NULL;
    const char *certificate_bytes = token_bytes ? (*env)->GetStringUTFChars(env, certificate, NULL) : NULL;
    const char *address_bytes = certificate_bytes ? (*env)->GetStringUTFChars(env, address, NULL) : NULL;
    int error = -1;
    if (address_bytes) {
        const struct phone_endpoint_config config = {
            .call_id = id_bytes,
            .registrar_uri = registrar_bytes,
            .answer_token = token_bytes,
            .tls_certificate_pem = certificate_bytes,
            .resolved_peer_address = address_bytes,
            .audio = PHONE_ENDPOINT_PLATFORM_AUDIO,
            .direction = outgoing ? PHONE_ENDPOINT_OUTGOING : PHONE_ENDPOINT_INCOMING,
            .setup_timeout_ms = (uint32_t)setup_timeout_ms,
            .live_timeout_ms = 3600000,
        };
        error = phone_endpoint_create(&owner->endpoint, &config, event_handler, owner);
    }
    if (address_bytes) (*env)->ReleaseStringUTFChars(env, address, address_bytes);
    if (certificate_bytes) (*env)->ReleaseStringUTFChars(env, certificate, certificate_bytes);
    if (token_bytes) (*env)->ReleaseStringUTFChars(env, token, token_bytes);
    if (registrar_bytes) (*env)->ReleaseStringUTFChars(env, registrar, registrar_bytes);
    if (id_bytes) (*env)->ReleaseStringUTFChars(env, call_id, id_bytes);
    if (error) {
        (*env)->DeleteGlobalRef(env, owner->owner);
        free(owner);
        return 0;
    }
    return (jlong)(intptr_t)owner;
}

JNIEXPORT jint JNICALL Java_com_basstok_app_JniPhoneEndpoint_nativeAnswer(JNIEnv *env, jobject self, jlong handle)
{
    (void)env; (void)self;
    struct android_endpoint *owner = (void *)(intptr_t)handle;
    return phone_endpoint_answer(owner->endpoint);
}

JNIEXPORT jint JNICALL Java_com_basstok_app_JniPhoneEndpoint_mute(JNIEnv *env, jobject self, jlong handle, jboolean muted)
{
    (void)env; (void)self;
    struct android_endpoint *owner = (void *)(intptr_t)handle;
    return phone_endpoint_mute(owner->endpoint, muted);
}

JNIEXPORT jint JNICALL Java_com_basstok_app_JniPhoneEndpoint_destroy(JNIEnv *env, jobject self, jlong handle)
{
    (void)self;
    struct android_endpoint *owner = (void *)(intptr_t)handle;
    phone_endpoint_hangup(owner->endpoint);
    int error = phone_endpoint_destroy(&owner->endpoint);
    if (error) return error;
    (*env)->DeleteGlobalRef(env, owner->owner);
    free(owner);
    return 0;
}
