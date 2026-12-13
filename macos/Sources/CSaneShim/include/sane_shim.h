#ifndef SANE_SHIM_H
#define SANE_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// SANE 1.0 ABI types (standard across sane-backends)
typedef unsigned char SANE_Byte;
typedef int SANE_Word;
typedef SANE_Word SANE_Bool;
typedef SANE_Word SANE_Int;
typedef char SANE_Char;
typedef SANE_Char *SANE_String;
typedef const SANE_Char *SANE_String_Const;
typedef void *SANE_Handle;
typedef SANE_Word SANE_Fixed;

#define SANE_FIXED_SCALE_SHIFT 16
#define SANE_FIX(v) ((SANE_Word)((v) * (1 << SANE_FIXED_SCALE_SHIFT)))

typedef enum {
    SANE_STATUS_GOOD = 0,
    SANE_STATUS_UNSUPPORTED = 1,
    SANE_STATUS_CANCELLED = 2,
    SANE_STATUS_DEVICE_BUSY = 3,
    SANE_STATUS_INVAL = 4,
    SANE_STATUS_EOF = 5,
    SANE_STATUS_JAMMED = 6,
    SANE_STATUS_NO_DOCS = 7,
    SANE_STATUS_COVER_OPEN = 8,
    SANE_STATUS_IO_ERROR = 9,
    SANE_STATUS_NO_MEM = 10,
    SANE_STATUS_ACCESS_DENIED = 11
} SANE_Status;

typedef enum {
    SANE_TYPE_BOOL = 0,
    SANE_TYPE_INT = 1,
    SANE_TYPE_FIXED = 2,
    SANE_TYPE_STRING = 3,
    SANE_TYPE_BUTTON = 4,
    SANE_TYPE_GROUP = 5
} SANE_Value_Type;

typedef enum {
    SANE_UNIT_NONE = 0,
    SANE_UNIT_PIXEL = 1,
    SANE_UNIT_BIT = 2,
    SANE_UNIT_MM = 3,
    SANE_UNIT_DPI = 4,
    SANE_UNIT_PERCENT = 5,
    SANE_UNIT_MICROSECOND = 6
} SANE_Unit;

typedef enum {
    SANE_CONSTRAINT_NONE = 0,
    SANE_CONSTRAINT_RANGE = 1,
    SANE_CONSTRAINT_WORD_LIST = 2,
    SANE_CONSTRAINT_STRING_LIST = 3
} SANE_Constraint_Type;

typedef enum {
    SANE_ACTION_GET_VALUE = 0,
    SANE_ACTION_SET_VALUE = 1,
    SANE_ACTION_SET_AUTO = 2
} SANE_Action;

typedef enum {
    SANE_FRAME_GRAY = 0,
    SANE_FRAME_RGB = 1,
    SANE_FRAME_RED = 2,
    SANE_FRAME_GREEN = 3,
    SANE_FRAME_BLUE = 4
} SANE_Frame;

typedef struct {
    SANE_String_Const name;
    SANE_String_Const vendor;
    SANE_String_Const model;
    SANE_String_Const type;
} SANE_Device;

typedef struct {
    SANE_Word min;
    SANE_Word max;
    SANE_Word quant;
} SANE_Range;

typedef struct {
    SANE_String_Const name;
    SANE_String_Const title;
    SANE_String_Const desc;
    SANE_Value_Type type;
    SANE_Unit unit;
    SANE_Int size;
    SANE_Int cap;
    SANE_Constraint_Type constraint_type;
    union {
        const SANE_String_Const *string_list;
        const SANE_Word *word_list;
        const SANE_Range *range;
    } constraint;
} SANE_Option_Descriptor;

typedef struct {
    SANE_Frame format;
    SANE_Bool last_frame;
    SANE_Int bytes_per_line;
    SANE_Int pixels_per_line;
    SANE_Int lines;
    SANE_Int depth;
} SANE_Parameters;

/// Loads libsane.1.dylib dynamically. Returns 1 on success, 0 if unavailable.
int sane_shim_load(char *err_buf, size_t err_buf_len);
int sane_shim_is_loaded(void);

SANE_Status sane_shim_init(SANE_Int *version_code);
void sane_shim_exit(void);
SANE_Status sane_shim_get_devices(const SANE_Device ***device_list, SANE_Bool local_only);
SANE_Status sane_shim_open(SANE_String_Const devicename, SANE_Handle *handle);
void sane_shim_close(SANE_Handle handle);
const SANE_Option_Descriptor *sane_shim_get_option_descriptor(SANE_Handle handle, SANE_Int option);
SANE_Status sane_shim_control_option(
    SANE_Handle handle,
    SANE_Int option,
    SANE_Action action,
    void *value,
    SANE_Int *info
);
SANE_Status sane_shim_get_parameters(SANE_Handle handle, SANE_Parameters *params);
SANE_Status sane_shim_start(SANE_Handle handle);
SANE_Status sane_shim_read(SANE_Handle handle, SANE_Byte *data, SANE_Int max_length, SANE_Int *length);
void sane_shim_cancel(SANE_Handle handle);
SANE_String_Const sane_shim_strstatus(SANE_Status status);

#ifdef __cplusplus
}
#endif

#endif /* SANE_SHIM_H */
