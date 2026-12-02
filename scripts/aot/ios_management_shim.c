/*
 * iOS AOT shim for jdk.management's com.sun.management.internal.OperatingSystemImpl.
 * ios-graal-jdk25 ships java.base (libjava-release.a) without libmanagement_ext.a, so we
 * provide the iOS-compatible OperatingSystemImpl JNI entry points directly here.
 */
#include <jni.h>
#include <mach/mach.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>

static jlong g_page_size = 0;

JNIEXPORT void JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_initialize0(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    g_page_size = sysconf(_SC_PAGESIZE);
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getCommittedVirtualMemorySize0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    struct task_basic_info t_info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&t_info, &count) != KERN_SUCCESS) return -1;
    return (jlong)t_info.virtual_size;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getTotalSwapSpaceSize0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return 0; /* iOS has no swap / blocks vm.swapusage */
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getFreeSwapSpaceSize0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return 0;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getProcessCpuTime0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0) return -1;
    jlong us = (jlong)usage.ru_utime.tv_sec * 1000000LL + usage.ru_utime.tv_usec +
               (jlong)usage.ru_stime.tv_sec * 1000000LL + usage.ru_stime.tv_usec;
    return us * 1000LL;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getFreeMemorySize0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    mach_msg_type_number_t count = HOST_VM_INFO_COUNT;
    vm_statistics_data_t vm_stats;
    if (host_statistics(mach_host_self(), HOST_VM_INFO, (host_info_t)&vm_stats, &count) != KERN_SUCCESS) return -1;
    if (g_page_size <= 0) g_page_size = sysconf(_SC_PAGESIZE);
    return (jlong)vm_stats.free_count * g_page_size;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getTotalMemorySize0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    jlong result = 0;
    int mib[2] = {CTL_HW, HW_MEMSIZE};
    size_t rlen = sizeof(result);
    if (sysctl(mib, 2, &result, &rlen, NULL, 0) != 0) return -1;
    return result;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getOpenFileDescriptorCount0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return -1;
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getMaxFileDescriptorCount0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    struct rlimit rlp;
    if (getrlimit(RLIMIT_NOFILE, &rlp) == -1) return -1;
    return (jlong)rlp.rlim_cur;
}

JNIEXPORT jdouble JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getCpuLoad0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return -1.0;
}

JNIEXPORT jdouble JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getProcessCpuLoad0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return -1.0;
}

JNIEXPORT jdouble JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getSingleCpuLoad0(JNIEnv *env, jobject mbean, jint cpuNum) {
    (void)env;
    (void)mbean;
    (void)cpuNum;
    return -1.0;
}

JNIEXPORT jint JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getHostConfiguredCpuCount0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return (jint)sysconf(_SC_NPROCESSORS_CONF);
}

JNIEXPORT jint JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getHostOnlineCpuCount0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return (jint)sysconf(_SC_NPROCESSORS_ONLN);
}

JNIEXPORT jlong JNICALL
Java_com_sun_management_internal_OperatingSystemImpl_getHostTotalCpuTicks0(JNIEnv *env, jobject mbean) {
    (void)env;
    (void)mbean;
    return -1;
}
