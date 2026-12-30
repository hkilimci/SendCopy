#ifndef SENDCOPY_CORE_H
#define SENDCOPY_CORE_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

/* ABI v4; handle 0 is invalid. JSON is UTF-8, with explicit length. */
uint32_t sc_abi_version(void);
uint64_t sc_engine_create(void);
int32_t sc_seed_generate(uint8_t *out_seed, size_t length);

/* Blocking: call off the UI thread. Every returned JSON string is owned by
 * Rust and must be released exactly once with sc_string_free. Input buffers
 * remain caller-owned and valid until the call returns. The seed is raw
 * 32-byte secret material, not a JSON field; persist in OS secure storage. It
 * opens the encrypted state of the device in the folder "stateDirectory" of
 * the configuration, which belongs to the core alone. */
char *sc_engine_connect(uint64_t handle, const uint8_t *config, size_t config_length,
                        const uint8_t *seed, size_t seed_length);
/* Commands on one handle may overlap: send, receive and wait for events on
 * separate threads. */
char *sc_engine_call(uint64_t handle, const uint8_t *request, size_t length);
/* Running transfers by ID with bytes processed on this device. */
char *sc_engine_progress(uint64_t handle);
/* Request cancellation of one transfer. 1 means it was running; its own
 * command returns the outcome. */
int32_t sc_engine_cancel(uint64_t handle, const uint8_t *transfer_id, size_t length);
/* Close ends the connection. Blocked commands return soon. */
int32_t sc_engine_close(uint64_t handle);
void sc_string_free(char *response);

#ifdef __cplusplus
}
#endif
#endif
