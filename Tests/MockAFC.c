// A tiny read-only AFC service for the test executable only. Fail if the
// reader opens the first phone, requests write access or leaks an open file.
#include <libimobiledevice/afc.h>
#include <assert.h>
#include <stdlib.h>
#include <string.h>

static char *phones[] = {"other", "00008030-1234", NULL};
static char *root[] = {"..", ".", "100APPLE", NULL};
static char *folder[] = {"IMG_0001.JPG", "IMG_0001.AAE", NULL};
static char *dir_info[] = {"st_ifmt", "S_IFDIR", NULL};
static char *file_info[] = {"st_ifmt", "S_IFREG", "st_size", "4",
                            "st_mtime", "1760000000000000000", NULL};
static const char *photo = "/DCIM/100APPLE/IMG_0001.JPG";
static int opened;

idevice_error_t idevice_get_device_list(char ***ids, int *count) {
    *ids = phones; *count = 2; return IDEVICE_E_SUCCESS;
}
idevice_error_t idevice_device_list_free(char **ids) { return IDEVICE_E_SUCCESS; }
idevice_error_t idevice_new(idevice_t *device, const char *id) {
    assert(strcmp(id, phones[1]) == 0);
    *device = (idevice_t)phones; return IDEVICE_E_SUCCESS;
}
idevice_error_t idevice_free(idevice_t device) { return IDEVICE_E_SUCCESS; }
afc_error_t afc_client_start_service(idevice_t device, afc_client_t *client, const char *label) {
    *client = (afc_client_t)device; return AFC_E_SUCCESS;
}
afc_error_t afc_client_free(afc_client_t client) { return AFC_E_SUCCESS; }
afc_error_t afc_read_directory(afc_client_t client, const char *path, char ***values) {
    if (!strcmp(path, "/DCIM")) *values = root;
    else if (!strcmp(path, "/DCIM/100APPLE")) *values = folder;
    else return AFC_E_OBJECT_NOT_FOUND;
    return AFC_E_SUCCESS;
}
afc_error_t afc_get_file_info(afc_client_t client, const char *path, char ***values) {
    if (!strcmp(path, "/DCIM/100APPLE")) *values = dir_info;
    else if (!strcmp(path, photo)) *values = file_info;
    else return AFC_E_OBJECT_NOT_FOUND;
    return AFC_E_SUCCESS;
}
afc_error_t afc_dictionary_free(char **dictionary) { return AFC_E_SUCCESS; }
afc_error_t afc_file_open(afc_client_t client, const char *path, afc_file_mode_t mode, uint64_t *handle) {
    assert(!opened && !strcmp(path, photo) && mode == AFC_FOPEN_RDONLY);
    opened = 1; *handle = 1; return AFC_E_SUCCESS;
}
afc_error_t afc_file_read(afc_client_t client, uint64_t handle, char *data, uint32_t length, uint32_t *received) {
    assert(opened && handle == 1 && length <= 4);
    memcpy(data, "test", length); *received = length; return AFC_E_SUCCESS;
}
afc_error_t afc_file_close(afc_client_t client, uint64_t handle) {
    assert(opened && handle == 1); opened = 0; return AFC_E_SUCCESS;
}
