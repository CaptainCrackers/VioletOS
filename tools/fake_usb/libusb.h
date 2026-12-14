/* The part of libusb-1.0 the host tools use, for a pretend phone (fake_phone.c):
 * tools/test_usb_access.py builds fogona-host and moto-package against it. */
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>

typedef struct fake_context libusb_context;
typedef struct fake_device libusb_device;
typedef struct fake_handle libusb_device_handle;

enum {
    LIBUSB_ERROR_IO = -1, LIBUSB_ERROR_INVALID_PARAM = -2, LIBUSB_ERROR_NO_DEVICE = -4,
    LIBUSB_ERROR_NOT_FOUND = -5, LIBUSB_ERROR_TIMEOUT = -7, LIBUSB_ERROR_PIPE = -9,
};
struct libusb_device_descriptor { uint16_t idVendor, idProduct; uint8_t iProduct; };
struct libusb_endpoint_descriptor { uint8_t bEndpointAddress, bmAttributes; uint16_t wMaxPacketSize; };
struct libusb_interface_descriptor { uint8_t bNumEndpoints; const struct libusb_endpoint_descriptor *endpoint; };
struct libusb_interface { const struct libusb_interface_descriptor *altsetting; int num_altsetting; };
struct libusb_config_descriptor { uint8_t bNumInterfaces; const struct libusb_interface *interface; };

int libusb_init(libusb_context **);
void libusb_exit(libusb_context *);
ssize_t libusb_get_device_list(libusb_context *, libusb_device ***);
void libusb_free_device_list(libusb_device **, int);
int libusb_get_device_descriptor(libusb_device *, struct libusb_device_descriptor *);
uint8_t libusb_get_bus_number(libusb_device *);
int libusb_get_port_numbers(libusb_device *, uint8_t *, int);
int libusb_open(libusb_device *, libusb_device_handle **);
void libusb_close(libusb_device_handle *);
libusb_device *libusb_get_device(libusb_device_handle *);
int libusb_get_string_descriptor_ascii(libusb_device_handle *, uint8_t, unsigned char *, int);
int libusb_get_configuration(libusb_device_handle *, int *);
int libusb_set_configuration(libusb_device_handle *, int);
int libusb_get_active_config_descriptor(libusb_device *, struct libusb_config_descriptor **);
void libusb_free_config_descriptor(struct libusb_config_descriptor *);
int libusb_claim_interface(libusb_device_handle *, int);
int libusb_release_interface(libusb_device_handle *, int);
int libusb_control_transfer(libusb_device_handle *, uint8_t, uint8_t, uint16_t, uint16_t, unsigned char *, uint16_t, unsigned);
int libusb_bulk_transfer(libusb_device_handle *, unsigned char, unsigned char *, int, int *, unsigned);
const char *libusb_error_name(int);
