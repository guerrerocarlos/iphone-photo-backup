#include <libimobiledevice/afc.h>
#include <dlfcn.h>

// Resolve the optional transport once. An incompatible library must not
// prevent the application from launching and using Image Capture.
#define AFC_SYMBOLS(X) \
    X(idevice_get_device_list) X(idevice_device_list_free) X(idevice_new) X(idevice_free) \
    X(afc_client_start_service) X(afc_client_free) X(afc_read_directory) X(afc_get_file_info) \
    X(afc_file_open) X(afc_file_close) X(afc_file_read) X(afc_dictionary_free)

typedef struct {
#define FIELD(name) __typeof__(&name) _Nonnull name;
    AFC_SYMBOLS(FIELD)
#undef FIELD
} AFCFunctions;

static inline const AFCFunctions * _Nullable loadAFC(const char * _Nonnull path) {
    void *library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!library) return NULL;
    static AFCFunctions functions;
#define LOAD(name) if (!(functions.name = dlsym(library, #name))) { dlclose(library); return NULL; }
    AFC_SYMBOLS(LOAD)
#undef LOAD
    return &functions;
}
#undef AFC_SYMBOLS
