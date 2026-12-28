// Timers for the code that runs most. Test builds only (TESTHOOK=1): anywhere
// else TWAB_PERF compiles to nothing. TWABTestHook.m logs the totals as
// [TWAB-Perf] every 30 seconds.
#pragma once
#ifdef TWAB_TEST_SERVER
#import <Foundation/Foundation.h>
#import <stdatomic.h>
#import <time.h>
typedef struct TWABPerfSite {
    const char *name;
    _Atomic uint64_t ns, calls, worst, mainNs;
    _Atomic int listed;
    struct TWABPerfSite *next;
} TWABPerfSite;
typedef struct { TWABPerfSite *site; uint64_t start; } TWABPerfScope;
#ifdef __cplusplus
extern "C" {
#endif
TWABPerfScope twab_perfBegin(TWABPerfSite *site);
void twab_perfEnd(TWABPerfScope *scope);
#ifdef __cplusplus
}
#endif
#define TWAB_PERF(n) static TWABPerfSite _twabSite = { .name = n }; \
    __attribute__((cleanup(twab_perfEnd), unused)) TWABPerfScope _twabScope = twab_perfBegin(&_twabSite);
#else
#define TWAB_PERF(n)
#endif
