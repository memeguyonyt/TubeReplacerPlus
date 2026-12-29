// Mbed TLS user configuration for TubeReplacer+ (included by every Mbed TLS source through MBEDTLS_USER_CONFIG_FILE)
// - its symbols stay inside each dylib (other tweaks may carry their own Mbed TLS)
// - iOS before 10 has no clock_gettime: TRTLS.m gives the millisecond clock
#pragma GCC visibility push(hidden)
#define MBEDTLS_PLATFORM_MS_TIME_ALT
