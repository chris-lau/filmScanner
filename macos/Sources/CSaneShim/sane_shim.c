#include "sane_shim.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef SANE_Status (*fn_sane_init)(SANE_Int *, void *);
typedef void (*fn_sane_exit)(void);
typedef SANE_Status (*fn_sane_get_devices)(const SANE_Device ***, SANE_Bool);
typedef SANE_Status (*fn_sane_open)(SANE_String_Const, SANE_Handle *);
typedef void (*fn_sane_close)(SANE_Handle);
typedef const SANE_Option_Descriptor *(*fn_sane_get_option_descriptor)(SANE_Handle, SANE_Int);
typedef SANE_Status (*fn_sane_control_option)(SANE_Handle, SANE_Int, SANE_Action, void *, SANE_Int *);
typedef SANE_Status (*fn_sane_get_parameters)(SANE_Handle, SANE_Parameters *);
typedef SANE_Status (*fn_sane_start)(SANE_Handle);
typedef SANE_Status (*fn_sane_read)(SANE_Handle, SANE_Byte *, SANE_Int, SANE_Int *);
typedef void (*fn_sane_cancel)(SANE_Handle);
typedef SANE_String_Const (*fn_sane_strstatus)(SANE_Status);

static void *g_sane_dl = NULL;
static fn_sane_init p_init = NULL;
static fn_sane_exit p_exit = NULL;
static fn_sane_get_devices p_get_devices = NULL;
static fn_sane_open p_open = NULL;
static fn_sane_close p_close = NULL;
static fn_sane_get_option_descriptor p_get_opt = NULL;
static fn_sane_control_option p_ctrl_opt = NULL;
static fn_sane_get_parameters p_get_params = NULL;
static fn_sane_start p_start = NULL;
static fn_sane_read p_read = NULL;
static fn_sane_cancel p_cancel = NULL;
static fn_sane_strstatus p_strstatus = NULL;

int sane_shim_is_loaded(void) {
    return g_sane_dl != NULL ? 1 : 0;
}

int sane_shim_load(char *err_buf, size_t err_buf_len) {
    if (g_sane_dl != NULL) {
        return 1;
    }

    const char *candidates[] = {
        "/opt/homebrew/lib/libsane.1.dylib",
        "/usr/local/lib/libsane.1.dylib",
        "/opt/local/lib/libsane.1.dylib",
        "libsane.1.dylib",
        "libsane.dylib",
        NULL
    };

    for (int i = 0; candidates[i] != NULL; i++) {
        void *h = dlopen(candidates[i], RTLD_LAZY | RTLD_LOCAL);
        if (h != NULL) {
            g_sane_dl = h;
            break;
        }
    }

    if (g_sane_dl == NULL) {
        if (err_buf && err_buf_len > 0) {
            snprintf(
                err_buf,
                err_buf_len,
                "libsane.1.dylib not found (install via 'brew install sane-backends')"
            );
        }
        return 0;
    }

    p_init = (fn_sane_init)dlsym(g_sane_dl, "sane_init");
    p_exit = (fn_sane_exit)dlsym(g_sane_dl, "sane_exit");
    p_get_devices = (fn_sane_get_devices)dlsym(g_sane_dl, "sane_get_devices");
    p_open = (fn_sane_open)dlsym(g_sane_dl, "sane_open");
    p_close = (fn_sane_close)dlsym(g_sane_dl, "sane_close");
    p_get_opt = (fn_sane_get_option_descriptor)dlsym(g_sane_dl, "sane_get_option_descriptor");
    p_ctrl_opt = (fn_sane_control_option)dlsym(g_sane_dl, "sane_control_option");
    p_get_params = (fn_sane_get_parameters)dlsym(g_sane_dl, "sane_get_parameters");
    p_start = (fn_sane_start)dlsym(g_sane_dl, "sane_start");
    p_read = (fn_sane_read)dlsym(g_sane_dl, "sane_read");
    p_cancel = (fn_sane_cancel)dlsym(g_sane_dl, "sane_cancel");
    p_strstatus = (fn_sane_strstatus)dlsym(g_sane_dl, "sane_strstatus");

    if (!p_init || !p_exit || !p_get_devices || !p_open || !p_close ||
        !p_get_opt || !p_ctrl_opt || !p_get_params || !p_start || !p_read || !p_cancel) {
        dlclose(g_sane_dl);
        g_sane_dl = NULL;
        if (err_buf && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "libsane.1.dylib missing required SANE 1.0 symbols");
        }
        return 0;
    }

    return 1;
}

SANE_Status sane_shim_init(SANE_Int *version_code) {
    return p_init ? p_init(version_code, NULL) : SANE_STATUS_UNSUPPORTED;
}

void sane_shim_exit(void) {
    if (p_exit) p_exit();
}

SANE_Status sane_shim_get_devices(const SANE_Device ***device_list, SANE_Bool local_only) {
    return p_get_devices ? p_get_devices(device_list, local_only) : SANE_STATUS_UNSUPPORTED;
}

SANE_Status sane_shim_open(SANE_String_Const devicename, SANE_Handle *handle) {
    return p_open ? p_open(devicename, handle) : SANE_STATUS_UNSUPPORTED;
}

void sane_shim_close(SANE_Handle handle) {
    if (p_close) p_close(handle);
}

const SANE_Option_Descriptor *sane_shim_get_option_descriptor(SANE_Handle handle, SANE_Int option) {
    return p_get_opt ? p_get_opt(handle, option) : NULL;
}

SANE_Status sane_shim_control_option(
    SANE_Handle handle,
    SANE_Int option,
    SANE_Action action,
    void *value,
    SANE_Int *info
) {
    return p_ctrl_opt ? p_ctrl_opt(handle, option, action, value, info) : SANE_STATUS_UNSUPPORTED;
}

SANE_Status sane_shim_get_parameters(SANE_Handle handle, SANE_Parameters *params) {
    return p_get_params ? p_get_params(handle, params) : SANE_STATUS_UNSUPPORTED;
}

SANE_Status sane_shim_start(SANE_Handle handle) {
    return p_start ? p_start(handle) : SANE_STATUS_UNSUPPORTED;
}

SANE_Status sane_shim_read(SANE_Handle handle, SANE_Byte *data, SANE_Int max_length, SANE_Int *length) {
    return p_read ? p_read(handle, data, max_length, length) : SANE_STATUS_UNSUPPORTED;
}

void sane_shim_cancel(SANE_Handle handle) {
    if (p_cancel) p_cancel(handle);
}

SANE_String_Const sane_shim_strstatus(SANE_Status status) {
    return p_strstatus ? p_strstatus(status) : "SANE unavailable";
}
