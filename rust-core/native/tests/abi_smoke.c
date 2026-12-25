#include "sendcopy_core.h"
#include <assert.h>
#include <string.h>

int main(void) {
    assert(sc_abi_version() == 3);
    uint8_t seed[32] = {0};
    assert(sc_seed_generate(seed, sizeof(seed)) == 1);
    assert(sc_seed_generate(seed, 31) == 0);
    const uint64_t engine = sc_engine_create();
    assert(engine != 0);
    char *r = sc_engine_progress(engine);
    assert(r != NULL && strstr(r, "\"ok\":true") != NULL);
    sc_string_free(r);
    const char req[] = "{\"op\":\"known_devices\"}";
    r = sc_engine_call(engine, (const uint8_t *)req, strlen(req));
    assert(r != NULL && strstr(r, "\"ok\":false") != NULL);
    sc_string_free(r);
    assert(sc_engine_cancel(engine, (const uint8_t *)"none", 4) == 0);
    assert(sc_engine_close(engine) == 1);
    r = sc_engine_progress(engine);
    assert(r != NULL && strstr(r, "\"ok\":false") != NULL);
    sc_string_free(r);
    return 0;
}
