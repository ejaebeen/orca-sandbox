/*
 * orca-ide-trampoline.c -- ORCASBX-22
 *
 * Small statically linked trampoline installed at /opt/Orca/orca-ide; the real
 * Orca Electron binary is moved to /opt/Orca/orca-ide.real by the Dockerfile.
 *
 * Why: the hardened orca-personal / orca-sandbox containers run with
 * `no-new-privileges:true` + `cap_drop: ALL`, which disables Chromium's setuid
 * sandbox helper (/opt/Orca/chrome-sandbox). When orcad spawns the embedded
 * browser sidecar (`/opt/Orca/orca-ide --serve ...`) without `--no-sandbox`,
 * Electron FATALs in the zygote before writing orca-runtime.json, and orcad
 * marks the browser permanently unavailable for the life of that process
 * (upstream stablyai/orca#76276 and stablyai/orca#77270 offer no env/flag to
 * inject the flag).
 *
 * Injection rules:
 *   - ELECTRON_RUN_AS_NODE set -> pure passthrough. The CLI resolver at
 *     /opt/Orca/resources/bin/orca-ide execs the binary in Node mode with
 *     this variable set; Node would choke on --no-sandbox.
 *   - argv already contains --no-sandbox -> passthrough (the GUI wrapper
 *     /usr/local/bin/orca-sandbox-launch already passes it; never duplicate).
 *   - otherwise -> exec /opt/Orca/orca-ide.real with --no-sandbox injected
 *     as the first argument after argv[0].
 *
 * This must stay a compiled binary (not a #! script): orcad's sidecar
 * resolver skips script candidates. The rename keeps the dirname of
 * /proc/self/exe at /opt/Orca, so Electron still resolves resources/.
 *
 * Hermetic tests compile this with -DORCA_IDE_REAL="..." pointing at a stub;
 * see tests/test_orca_sidecar_wrapper.sh.
 */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef ORCA_IDE_REAL
#define ORCA_IDE_REAL "/opt/Orca/orca-ide.real"
#endif

#define NO_SANDBOX_FLAG "--no-sandbox"

/* Exec the real binary; on success this never returns. */
static int exec_real(char **argv)
{
    execv(ORCA_IDE_REAL, argv);
    fprintf(stderr, "orca-ide trampoline: failed to exec %s: %s\n",
            ORCA_IDE_REAL, strerror(errno));
    return 127;
}

int main(int argc, char **argv)
{
    if (argv == NULL || argc < 1 || argv[0] == NULL) {
        fprintf(stderr, "orca-ide trampoline: missing argv[0]\n");
        return 1;
    }

    /* CLI node mode: hand off untouched. */
    if (getenv("ELECTRON_RUN_AS_NODE") != NULL) {
        return exec_real(argv);
    }

    /* Never duplicate an explicit --no-sandbox (GUI wrapper path). */
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], NO_SANDBOX_FLAG) == 0) {
            return exec_real(argv);
        }
    }

    /* Inject --no-sandbox right after argv[0]. */
    char **new_argv = calloc((size_t)argc + 2, sizeof(char *));
    if (new_argv == NULL) {
        fprintf(stderr, "orca-ide trampoline: out of memory\n");
        return 1;
    }
    new_argv[0] = argv[0];
    new_argv[1] = NO_SANDBOX_FLAG;
    for (int i = 1; i < argc; i++) {
        new_argv[i + 1] = argv[i];
    }
    new_argv[argc + 1] = NULL;

    int rc = exec_real(new_argv);
    free(new_argv); /* only reached when exec failed */
    return rc;
}