/* Android bridge. Do not use NewStringUTF: JNI modified UTF-8 is not JSON UTF-8. */
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "sendcopy_core.h"

static jbyteArray response(JNIEnv *env, char *value) {
    if (!value) return NULL;
    size_t length = strlen(value);
    if (length > INT32_MAX) { sc_string_free(value); return NULL; }
    jbyteArray result = (*env)->NewByteArray(env, (jsize)length);
    if (result) (*env)->SetByteArrayRegion(env, result, 0, (jsize)length, (jbyte *)value);
    sc_string_free(value);
    return result;
}

static uint8_t *copy_bytes(JNIEnv *env, jbyteArray input, size_t *length, size_t max) {
    *length = 0;
    if (!input) return NULL;
    jsize n = (*env)->GetArrayLength(env, input);
    if (n <= 0 || (size_t)n > max) return NULL;
    uint8_t *buffer = malloc((size_t)n);
    if (!buffer) return NULL;
    (*env)->GetByteArrayRegion(env, input, 0, n, (jbyte *)buffer);
    if ((*env)->ExceptionCheck(env)) { free(buffer); return NULL; }
    *length = (size_t)n;
    return buffer;
}

static void wipe(uint8_t *p, size_t n) {
    volatile uint8_t *cursor = p;
    while (n--) *cursor++ = 0;
}

JNIEXPORT jint JNICALL Java_com_sendcopy_core_NativeCore_nativeVersion(JNIEnv *env, jclass klass) {
    (void)env; (void)klass;
    return (jint)sc_abi_version();
}

JNIEXPORT jlong JNICALL Java_com_sendcopy_core_NativeCore_nativeCreate(JNIEnv *env, jclass klass) {
    (void)env; (void)klass;
    return (jlong)sc_engine_create();
}

JNIEXPORT jbyteArray JNICALL Java_com_sendcopy_core_NativeCore_nativeGenerateSeed(JNIEnv *env, jclass klass) {
    (void)klass;
    uint8_t seed[32];
    if (!sc_seed_generate(seed, sizeof(seed))) return NULL;
    jbyteArray result = (*env)->NewByteArray(env, sizeof(seed));
    if (result) (*env)->SetByteArrayRegion(env, result, 0, sizeof(seed), (jbyte *)seed);
    wipe(seed, sizeof(seed));
    return result;
}

JNIEXPORT jbyteArray JNICALL Java_com_sendcopy_core_NativeCore_nativeConnect(JNIEnv *env, jclass klass, jlong handle, jbyteArray config, jbyteArray key) {
    (void)klass;
    size_t config_len, seed_len;
    uint8_t *c = copy_bytes(env, config, &config_len, 1024*1024);
    if ((*env)->ExceptionCheck(env)) return NULL;
    uint8_t *seed = copy_bytes(env, key, &seed_len, 32);
    if ((*env)->ExceptionCheck(env)) { free(c); return NULL; }
    char *result = sc_engine_connect((uint64_t)handle, c, config_len, seed, seed_len);
    free(c);
    if (seed) { wipe(seed, seed_len); free(seed); }
    return response(env, result);
}

JNIEXPORT jbyteArray JNICALL Java_com_sendcopy_core_NativeCore_nativeCall(JNIEnv *env, jclass klass, jlong handle, jbyteArray input) {
    (void)klass;
    size_t length;
    uint8_t *bytes = copy_bytes(env, input, &length, 1024*1024);
    if ((*env)->ExceptionCheck(env)) return NULL;
    char *result = sc_engine_call((uint64_t)handle, bytes, length);
    free(bytes);
    return response(env, result);
}

JNIEXPORT jbyteArray JNICALL Java_com_sendcopy_core_NativeCore_nativeProgress(JNIEnv *env, jclass klass, jlong handle) {
    (void)klass;
    return response(env, sc_engine_progress((uint64_t)handle));
}

JNIEXPORT jint JNICALL Java_com_sendcopy_core_NativeCore_nativeCancel(JNIEnv *env, jclass klass, jlong handle, jbyteArray transfer_id) {
    (void)klass;
    size_t length;
    uint8_t *id = copy_bytes(env, transfer_id, &length, 64);
    if ((*env)->ExceptionCheck(env)) return 0;
    jint result = (jint)sc_engine_cancel((uint64_t)handle, id, length);
    free(id);
    return result;
}

JNIEXPORT jint JNICALL Java_com_sendcopy_core_NativeCore_nativeClose(JNIEnv *env, jclass klass, jlong handle) {
    (void)env; (void)klass;
    return (jint)sc_engine_close((uint64_t)handle);
}
