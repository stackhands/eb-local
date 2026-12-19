/*
 * armmask: present another aarch64 CPU's capabilities to the dynamically
 * linked processes of a tree, without a VM.
 *
 * aarch64 software learns the CPU three ways: getauxval(AT_HWCAP/AT_HWCAP2)
 * (Highway, most runtime dispatchers), /proc/cpuinfo (GCC -mcpu=native,
 * archspec, EESSI archdetect, OpenBLAS getarch), and MRS reads of ID
 * registers, which the kernel emulates without a signal. This library covers
 * the first by interposing getauxval; eb-local covers the second with a
 * bind-mounted cpuinfo. The third cannot be reached from userspace.
 *
 * ARMMASK_HWCAP and ARMMASK_HWCAP2 hold the words to keep, in hexadecimal;
 * the result is the real word AND the kept one. Without ARMMASK_HWCAP the
 * library does nothing.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdlib.h>
#include <sys/auxv.h>

typedef unsigned long (*getauxval_fn)(unsigned long);

static int mask_hwcap, mask_hwcap2;
static unsigned long hwcap_keep, hwcap2_keep;

static int parse_keep(const char *s, unsigned long *out)
{
    char *end = NULL;
    if (!s || !*s)
        return -1;
    errno = 0;
    unsigned long v = strtoul(s, &end, 16);
    if (errno != 0 || end == s || *end != '\0')
        return -1;
    *out = v;
    return 0;
}

__attribute__((constructor)) static void armmask_init(void)
{
    const char *on = getenv("ARMMASK_HWCAP");
    if (!on || !*on)
        return;
    if (parse_keep(on, &hwcap_keep) != 0)
        hwcap_keep = 0;
    mask_hwcap = 1;
    /* An unset HWCAP2 word is left alone. Zeroing it hides every feature
     * the keep list never named. A present word that does not parse keeps
     * nothing, the same as a bad HWCAP word. */
    const char *hw2 = getenv("ARMMASK_HWCAP2");
    if (hw2 && *hw2) {
        if (parse_keep(hw2, &hwcap2_keep) != 0)
            hwcap2_keep = 0;
        mask_hwcap2 = 1;
    }
}

unsigned long getauxval(unsigned long type)
{
    static getauxval_fn real;
    if (!real)
        real = (getauxval_fn)dlsym(RTLD_NEXT, "getauxval");
    unsigned long v = real(type);
    if (type == AT_HWCAP)
        return mask_hwcap ? v & hwcap_keep : v;
    if (type == AT_HWCAP2)
        return mask_hwcap2 ? v & hwcap2_keep : v;
    return v;
}
