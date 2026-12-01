// loginwindow's Metal shader cache.
//
// loginwindow runs as root until a user logs in, then as that user with the real uid left at 0 (setreuid, seteuid).
// libSystem works out the per-user folders (confstr _CS_DARWIN_USER_CACHE_DIR) once per process and keeps root's
// after the switch, so from the login on Metal looks for loginwindow's shader cache inside root's cache folder, which
// the user's euid may not enter ("Failed to get cache main folder: mkdir failed ... errno = 13"). Nothing is cached:
// every pipeline of the lock screen is compiled again at each screen lock, about 40 of them, 1.2-1.8 s on an Iris Xe
// before the screen locks, and the clock's 15 every minute while it stays locked.
//
// Metal opens its disk cache at the first compile, not when it makes the device, and goes on using the files it
// opened. The plugin is loaded when loginwindow first lists the GPUs, seconds before anyone logs in: a small library,
// a specialized function and a compute pipeline compiled then on each device open both the library and the function
// cache as root. The cache stays in root's folder, which the user can neither read nor write, and serves the whole
// session. If the login comes first, nothing is opened and loginwindow compiles as before.
//
// One line in the system log says what happened. On by default; nvlwcache=0 on the boot line turns it off.

#define NVMTL_LWCACHE_DEFAULT 1

static int nvmtl_lwcache_wanted(void)
{
    int on = NVMTL_LWCACHE_DEFAULT;
    char ba[1024] = {0}; size_t n = sizeof ba - 1;
    if (sysctlbyname("kern.bootargs", ba, &n, NULL, 0) != 0) return on;
    char *save = NULL;
    for (char *t = strtok_r(ba, " ", &save); t; t = strtok_r(NULL, " ", &save)) {
        if (!strcmp(t, "nvlwcache=1")) on = 1;
        else if (!strcmp(t, "nvlwcache=0")) on = 0;
    }
    return on;
}

// Compiles on one device; on failure, names the step and the error in why.
static int nvmtl_lwcache_open(id<MTLDevice> dev, char *why, size_t len)
{
    NSError *err = nil;
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                     "constant bool nvlw [[function_constant(0)]];\n"
                     "kernel void nvlw_open(device uint *a [[buffer(0)]], uint i [[thread_position_in_grid]])"
                     " { a[i] = nvlw ? a[i] + 1u : a[i]; }\n";
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    bool yes = true;
    [cv setConstantValue:&yes type:MTLDataTypeBool atIndex:0];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"nvlw_open" constantValues:cv error:&err] : nil;
    id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
    if (ps) return 1;
    snprintf(why, len, "%s: no %s (%s)", dev.name.UTF8String ?: "?", !lib ? "library" : !fn ? "function" : "pipeline",
             err.localizedDescription.UTF8String ?: "no error given");
    return 0;
}

// The one line for the system log. opened: devices whose cache opened, of all; late: the user logged in meanwhile.
static void nvmtl_lwcache_report(char *line, size_t len, unsigned opened, unsigned all, unsigned long long ms, int late,
                                 const char *why)
{
    if (!all) snprintf(line, len, "lwcache: no GPU listed - loginwindow's shader cache not opened");
    else if (opened == all && !late) snprintf(line, len, "lwcache: loginwindow's shader cache opened as root on %u GPU(s) in %llu ms", all, ms);
    else snprintf(line, len, "lwcache: loginwindow's shader cache opened as root on %u of %u GPU(s) in %llu ms%s%s%s", opened, all, ms,
                  late ? "; the user logged in meanwhile, so it may have stayed closed" : "", why && *why ? "; " : "", why ? why : "");
}

static void nvmtl_lwcache_run(void)
{
    @autoreleasepool {
        const uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
        if (geteuid() != 0) { syslog(LOG_NOTICE, "NullMoth: lwcache: the user logged in first - loginwindow's shader cache not opened"); return; }
        unsigned opened = 0;
        char why[256] = "", line[512];
        for (id<MTLDevice> dev in all) if (nvmtl_lwcache_open(dev, why, sizeof why)) opened++;
        nvmtl_lwcache_report(line, sizeof line, opened, (unsigned)all.count,
                             (clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1000000ull, geteuid() != 0, why);
        syslog(opened == all.count && all.count ? LOG_NOTICE : LOG_ERR, "NullMoth: %s", line);
    }
}

__attribute__((constructor)) static void nvmtl_loginwindow_cache(void)
{
    const char *me = getprogname();
    if (!me || strcmp(me, "loginwindow") || getuid() != 0 || geteuid() != 0 || !nvmtl_lwcache_wanted()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Not inline: the plugin is being loaded while Metal lists the GPUs, and the list is complete only afterwards.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ nvmtl_lwcache_run(); });
    });
}
